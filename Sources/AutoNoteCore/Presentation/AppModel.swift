import Foundation
import Observation
import os

private let logger = Logger(subsystem: "com.yutaokoshi.autonote", category: "AppModel")

public enum UserAction: Equatable, Sendable {
    case start, stop, pause, resume, bookmark(String?), cancelCountdown, setLanguage(Language), regenerate(MeetingID)
    case delete(MeetingID), rerunAutomation(name: String, meetingID: MeetingID), importAudio(URL, startedAt: Date?)
    case openLatestMinutes, open(MeetingID), notice(UserNoticeAction), toggleRecording, togglePause
    /// The microphone only; system audio is recorded as usual. The toggle does nothing outside a recording.
    case setMicrophoneMuted(Bool), toggleMicrophoneMute
    case redetectClaude, redetectClaudeAndRerun(MeetingID), retryModelDownload, installGuide
    case merge([MeetingID])
    /// × on a meeting's 「完全な無音でした」 line in the list.
    case dismissMicSilence(MeetingID)
    /// A change to the questions to ask (the draft or a meeting's).
    case editQuestion(LiveQuestionEdit, in: LiveQuestionScope)
    /// 「翻訳する」 / 「訳し直す」 / 「再試行」 of a meeting's transcript.
    case translate(MeetingID)
    /// The 「訳文」 switch (app-wide, saved in the settings).
    case setTranslationShown(Bool)
}

/// Everything the menu bar and the window show, gathered from the app's ports.
@MainActor @Observable public final class AppModel {
    /// The green band after a recording stops: which meeting and how long it was.
    public struct StoppedBand: Equatable, Sendable {
        public var id: MeetingID
        public var seconds: Int
        public init(id: MeetingID, seconds: Int) { self.id = id; self.seconds = seconds }
    }

    /// Minutes that were just written for the selected meeting, and where.
    public struct JustSaved: Equatable, Sendable {
        public var id: MeetingID
        public var path: String
        public init(id: MeetingID, path: String) { self.id = id; self.path = path }
    }

    public private(set) var recorder: RecorderSnapshot = .idle(language: .ja)
    /// From `RecorderPort.elapsed()` (ruling X25), falling back to `now - startedAt`; nil when not recording.
    public private(set) var elapsedSeconds: Int?
    public private(set) var queue: QueueStatus = .empty
    public private(set) var meetings: [MeetingRow] = []
    public private(set) var live = LiveTranscriptBuffer()
    public private(set) var outputFolderAvailable = true
    public private(set) var automationFailures: [AutomationRunRecord] = []
    /// Notices that need an answer in the window's band: too short, interrupted, overwrite.
    public private(set) var prompts: [UserNotice] = []
    public private(set) var diskWarning: String?
    public private(set) var lastError: String?
    public var selectedMeetingID: MeetingID? {
        didSet { if let j = justSaved, j.id != selectedMeetingID { justSaved = nil } }
    }
    /// Output folder and Claude Code from `ReadinessPort.current()`; the model from `ReadinessPort.updates()`.
    public private(set) var readiness: Readiness = .assumedReady
    /// The app sets these at launch and whenever the settings are saved; `menuBar(now:)` shows them.
    public var shortcuts = Shortcuts()
    /// The recording meter; nil unless recording, paused or in the grace period with a meeting.
    public private(set) var inputLevel: InputLevel?
    /// Meetings recorded in this launch whose minutes may still auto-select in the window. Regenerating, rerunning
    /// or importing never adds one, so those never move the selection.
    public private(set) var recordedThisSession: Set<MeetingID> = []
    public private(set) var stoppedBand: StoppedBand?
    public private(set) var justSaved: JustSaved?
    /// 「n 秒前に更新」 of the recording meeting's live summary, rebuilt on the 1-second tick; nil unless recording
    /// (or paused / in the grace period) with a result for that meeting.
    public private(set) var liveSummaryUpdatedText: String?
    /// The newest live summary update per meeting received in this launch.
    private var liveSummaries: [MeetingID: LiveSummaryUpdate] = [:]
    /// The newest suggestions per meeting received in this launch.
    private var suggestionUpdates: [MeetingID: SuggestionUpdate] = [:]
    /// The questions to ask: the draft (read at launch) and the meetings read so far (`loadQuestions`, a recording
    /// start), kept current by `LiveQuestionsPort.updates()`.
    public private(set) var questionLists: [LiveQuestionScope: [LiveQuestion]] = [:]
    /// The app sets this at launch and whenever the settings are saved: whether the recording screen shows the
    /// live summary pane (`LiveSummaryPresentation.recordingMode`).
    public var liveSummaryEnabled = false
    /// Withdraws the system notification of a prompt answered or resolved elsewhere (the app points it at
    /// `UserNotifier.withdraw(id:)`), so Notification Center keeps no stale buttons.
    /// True while the window's minutes editor holds unsaved edits (the app wires it to the editor). A stop does not
    /// move the selection away from them.
    /// Each meeting's post-recording translation job while one runs or failed (`TranslationPort.updates()`).
    public private(set) var translationJobs: [MeetingID: TranslationJobState] = [:]
    /// Grows with each finished translation of a meeting, so its views re-read the stored translation.
    public private(set) var translationRevisions: [MeetingID: Int] = [:]
    /// The recording meeting's live translations by `TranslationKey.live`; cleared when a recording starts.
    public private(set) var liveTranslations: [String: LiveTranslatedLine] = [:]
    /// The recording meeting's live summary translation (newest); cleared when a recording starts.
    public private(set) var liveSummaryTranslation: SummaryTranslationDocument?
    /// Whether the meeting screens may offer 「翻訳する」 (re-read with `refresh()`).
    public private(set) var translationAvailability: TranslationAvailability = .runtimeUnavailable
    /// The 「訳文」 switch. The app sets it at launch and after a settings save; `.setTranslationShown` changes it.
    public var translationShown = true
    /// The updater's menu line (`UpdateStatus.menuItem`); the app's updater sets it.
    public var updateMenuItem: MenuItem?
    @ObservationIgnored public var hasUnsavedEdits: @MainActor () -> Bool = { false }
    @ObservationIgnored public var withdrawNotice: (@MainActor (String) async -> Void)?

    @ObservationIgnored private let ports: AppPorts
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timeZone: TimeZone
    /// Put away in this launch; a reload that read the rows just before must not bring the line back.
    @ObservationIgnored private var micSilenceSeen: Set<MeetingID> = []
    @ObservationIgnored private var queueKey: [String] = []
    /// For `settle()`: streams subscribed so far and stream elements applied so far.
    @ObservationIgnored private var subscribed = 0
    @ObservationIgnored private var applied = 0
    @ObservationIgnored private var levelTracker = InputLevelTracker()
    @ObservationIgnored private let bandDuration: Duration

    private static let streamCount = 10
    private static let refreshInterval: Duration = .seconds(30)
    private static let tickInterval: Duration = .seconds(1)

    public init(ports: AppPorts, now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current,
                bandDuration: Duration = .seconds(5)) {
        self.ports = ports
        self.now = now
        self.timeZone = timeZone
        self.bandDuration = bandDuration
    }

    /// Subscribes to every port until the calling task is cancelled.
    public func run() async {
        for record in await ports.automations.recentRuns(limit: 20).reversed() { apply(record) }
        recorder = await ports.recorder.current()
        await updateElapsed()
        queue = await ports.queue.status()
        queueKey = Self.key(queue)
        syncOverwritePrompts()
        readiness = await ports.readiness.current()
        translationAvailability = await ports.translation.availability()
        await refreshRows()
        await loadQuestions(.draft)

        let ports = ports
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.consume(await ports.recorder.snapshots()) { await self.apply($0) } }
            group.addTask { await self.consume(await ports.events.events()) { await self.apply($0) } }
            group.addTask { await self.consume(await ports.queue.updates()) { await self.apply($0) } }
            group.addTask { await self.consume(await ports.live.updates()) { await self.applyLive($0) } }
            group.addTask { await self.consume(await ports.automations.records()) { await self.apply($0) } }
            group.addTask { await self.consume(await ports.readiness.updates()) { await self.applyModel($0) } }
            group.addTask { await self.consume(await ports.liveSummary.updates()) { await self.applyLiveSummary($0) } }
            group.addTask { await self.consume(await ports.questions.updates()) { await self.applyQuestions($0) } }
            group.addTask { await self.consume(await ports.translation.updates()) { await self.applyTranslation($0) } }
            group.addTask { await self.consume(await ports.suggestions.updates()) { await self.applySuggestions($0) } }
            group.addTask { await self.every(Self.refreshInterval) { await self.refresh() } }
            group.addTask { await self.every(Self.tickInterval) { await self.updateElapsed() } }
        }
    }

    /// Re-reads the output folder, Claude Code, the model fit warnings and the meeting list. The model keeps following
    /// `updates()`.
    public func refresh() async {
        let fresh = await ports.readiness.current()
        readiness = Readiness(outputFolder: fresh.outputFolder, model: readiness.model, claude: fresh.claude, fit: fresh.fit)
        translationAvailability = await ports.translation.availability()
        await refreshRows()
    }

    private func refreshRows() async {
        syncOverwritePrompts()
        outputFolderAvailable = await ports.outputFolder.isAvailable()
        await reloadMeetings()
    }

    private func reloadMeetings() async {
        do {
            let rows = try await ports.meetings.rows()
            meetings = rows.map(withoutSeenMicSilence)
            meetingsChanged()
        } catch {
            lastError = CommandRouter.ipcError(error).message
        }
    }

    /// The person clicked a meeting in the list. Opening it puts its 「完全な無音でした」 line away, and so does leaving
    /// the one shown until now. The selections the app makes itself (a stop, finished minutes) do neither: nobody may
    /// have been looking, and the line would be gone before anyone read it.
    public func selectInList(_ id: MeetingID?) async {
        let left = selectedMeetingID
        selectedMeetingID = id
        if let left, left != id { await opened(left) }
        if let id { await opened(id) }
    }

    /// The person closed the window; the meeting it showed was open.
    public func windowClosed() async {
        if let id = selectedMeetingID { await opened(id) }
    }

    /// Only a meeting with the line is recorded; one not listed yet (a notice tap that launched the app) counts too,
    /// the one being recorded does not.
    private func opened(_ id: MeetingID) async {
        guard recorder.meetingID != id else { return }
        if let row = meetings.first(where: { $0.id == id.rawValue }), row.micSilentNotice == nil { return }
        do { try await putMicSilenceAway(id) } catch {
            logger.error("\(id.rawValue, privacy: .public): could not remember the opened meeting (\(String(describing: type(of: error)), privacy: .public))")
        }
    }

    private func putMicSilenceAway(_ id: MeetingID) async throws {
        try await ports.meetings.markMicSilenceSeen(id)
        micSilenceSeen.insert(id)
        meetings = meetings.map(withoutSeenMicSilence)
    }

    private func withoutSeenMicSilence(_ row: MeetingRow) -> MeetingRow {
        guard row.micSilentNotice != nil, micSilenceSeen.contains(MeetingID(rawValue: row.id)) else { return row }
        var row = row
        row.micSilentSeen = true
        return row
    }

    /// Minutes for `id` are written. Selects it in the open window only for a meeting recorded in this launch, once,
    /// and never away from a selected meeting whose minutes the user may be editing. Never opens a window.
    /// - Returns: whether the selection moved to `id`.
    @discardableResult public func minutesReady(_ id: MeetingID, path: String?, windowOpen: Bool) -> Bool {
        let recorded = recordedThisSession.remove(id) != nil
        guard recorded, windowOpen else { return false }
        let selectedState = selectedMeetingID.flatMap { sel in meetings.first { $0.id == sel.rawValue }?.state }
        guard selectedMeetingID == nil || selectedMeetingID == id || selectedState != .minutesGenerated else { return false }
        selectedMeetingID = id
        justSaved = path.map { JustSaved(id: id, path: $0) }
        return true
    }

    /// The window's readiness bands, without what the selected meeting's failure band already says.
    public func readinessBands(home: String) -> [ReadinessRow] {
        ReadinessPresentation.bands(readiness, home: home, failure: selectedFailure)
    }

    /// The failure band the selected meeting shows (`FailureBand`), or nil.
    private var selectedFailure: FailureExplanation? {
        guard let id = selectedMeetingID?.rawValue, let row = meetings.first(where: { $0.id == id }),
              let source = FailureExplanation.source(row: row, item: FailureExplanation.queueItem(for: id, in: queue.items))
        else { return nil }
        return FailureExplanation.make(source, outputFolderPath: readiness.outputFolder.path)
    }

    public func menuBar(now: Date) -> MenuBarPresentation {
        MenuBarPresentation.make(recorder: recorder, elapsedSeconds: elapsedSeconds, queue: queue,
                                 readiness: readiness,
                                 latestMinutesAvailable: meetings.contains { $0.filePath != nil }, rows: meetings,
                                 automationFailures: automationFailures, shortcuts: shortcuts, update: updateMenuItem,
                                 recordingLoss: prompts, now: now, timeZone: timeZone)
    }

    /// `origin` is where the person asked (the recorder logs it with the transition). The main window's views use the
    /// default; the menu bar, the shortcuts, notifications and quitting pass their own.
    public func perform(_ a: UserAction, from origin: RecordingControlOrigin = .window) async {
        do {
            try await execute(a, origin: origin)
            lastError = nil
        } catch {
            lastError = CommandRouter.ipcError(error).message
        }
    }

    public func noticePosted(_ n: UserNotice) {
        switch n {
        // A loss while recording too: a system notification is hidden while the screen is shared or when
        // notifications are off, and this is the moment something can still be done about it.
        case .recordingTooShort, .interruptedRecordingFound, .overwriteConfirmation, .recordingLoss:
            if !prompts.contains(where: { $0.id == n.id }) { prompts.append(n) }
        default:
            break
        }
    }

    public func noticeWithdrawn(id: String) { prompts.removeAll { $0.id == id } }

    /// The newest live summary update of `id` received in this launch (the post-stop views fall back to the file).
    public func liveSummary(for id: MeetingID) -> LiveSummaryUpdate? { liveSummaries[id] }

    /// The newest suggestions of `id` received in this launch (the post-stop views fall back to the file).
    public func suggestions(for id: MeetingID) -> SuggestionUpdate? { suggestionUpdates[id] }

    /// The questions of `scope` as last read; empty until loaded.
    public func questions(_ scope: LiveQuestionScope) -> [LiveQuestion] { questionLists[scope] ?? [] }

    /// Reads `scope`'s questions once (a view showing a meeting, a recording start). After that the repository's
    /// updates keep it current, so a read is never put over a list an update already set (it could be older).
    public func loadQuestions(_ scope: LiveQuestionScope) async {
        guard questionLists[scope] == nil else { return }
        let items = await ports.questions.list(scope)
        if questionLists[scope] == nil { questionLists[scope] = items }
    }

    public func quitDecision(reason: QuitReason) -> QuitDecision { QuitPolicy.decide(recorder.state, reason: reason) }

    /// Test hook: waits (up to about 2 s each) until `run()` has subscribed to every stream and then until no
    /// stream element arrived for a few rounds.
    func settle() async {
        for _ in 0..<400 where subscribed < Self.streamCount {
            try? await Task.sleep(for: .milliseconds(5))
        }
        var quiet = 0
        var last = applied
        for _ in 0..<400 where quiet < 4 {
            try? await Task.sleep(for: .milliseconds(5))
            if applied == last { quiet += 1 } else { quiet = 0; last = applied }
        }
    }

    // MARK: - Actions

    private func execute(_ a: UserAction, origin: RecordingControlOrigin) async throws {
        let r = ports.recorder
        switch a {
        case .start: try await r.start(language: nil, origin: origin)
        case .stop: try await r.stop(origin: origin)
        case .pause: try await r.pause(origin: origin)
        case .resume: try await r.resume(origin: origin)
        case .bookmark(let note): _ = try await r.bookmark(note: note)
        case .cancelCountdown: await r.cancelCountdown(origin: origin)
        case .setLanguage(let l): await r.setLanguage(l)
        case .regenerate(let id): try await ports.queue.regenerate(id)
        case .delete(let id): try await ports.queue.delete(id)
        case .rerunAutomation(let name, let id): apply(try await ports.automations.run(name: name, meetingID: id))
        case .importAudio(let file, let startedAt):
            selectedMeetingID = try await ports.meetings.importAudio(file, startedAt: startedAt)
            await refresh()
        case .merge(let ids):
            selectedMeetingID = try await ports.meetings.merge(ids)
            await refresh()
        case .openLatestMinutes:
            guard let file = try await ports.meetings.latestMinutesFile() else { throw AppCommandError.notFound("議事録がまだありません") }
            await ports.opener.open(file)
        case .open(let id):
            selectedMeetingID = id
            await opened(id)
        case .dismissMicSilence(let id): try await putMicSilenceAway(id)
        case .notice(let action): try await handle(action, origin: origin)
        case .toggleRecording:
            // A manual start from the countdown discards it (§5.9); the grace period stops (ruling X34).
            switch recorder.state {
            case .idle, .countdown: try await r.start(language: nil, origin: origin)
            case .recording, .paused, .grace: try await r.stop(origin: origin)
            }
        case .togglePause:
            switch recorder.state {
            case .recording: try await r.pause(origin: origin)
            case .paused: try await r.resume(origin: origin)
            case .idle, .countdown, .grace: break
            }
        case .setMicrophoneMuted(let muted): try await r.setMicrophoneMuted(muted, origin: origin)
        case .toggleMicrophoneMute:
            switch recorder.state {
            case .recording, .paused, .grace: try await r.setMicrophoneMuted(!recorder.micMuted, origin: origin)
            case .idle, .countdown: break
            }
        case .redetectClaude:
            readiness.claude = await ports.readiness.redetectClaude()
        case .redetectClaudeAndRerun(let id):
            readiness.claude = await ports.readiness.redetectClaude()
            guard readiness.claude.found else { throw AppCommandError.notFound("Claude Code（claude）が見つかりません") }
            try await ports.queue.retry(id)
        case .retryModelDownload: await ports.readiness.retryModelDownload()
        case .installGuide: await ports.readiness.installGuide()
        case .editQuestion(let edit, let scope):
            // The change comes back through `updates()` in order with the live summary's marks.
            await ports.questions.apply(edit, to: scope)
        case .translate(let id):
            try await ports.translation.translate(id)
        case .setTranslationShown(let shown):
            translationShown = shown
            await ports.translation.setShown(shown)
        }
    }

    private func handle(_ action: UserNoticeAction, origin: RecordingControlOrigin) async throws {
        switch action {
        case .cancelCountdown, .startNow, .registerDevice:
            await ports.recorder.handleNotice(action, origin: origin)
        case .openMeeting(let id):
            selectedMeetingID = id
            await opened(id)
        case .retry(let id):
            try await ports.queue.retry(id)
        case .resolveOverwrite(let id, let overwrite):
            try await ports.queue.resolveOverwrite(id, overwrite: overwrite)
            await resolved(UserNotice.overwriteConfirmation(id).id)
        case .transcribeTooShort(let id):
            try await ports.queue.acceptShortRecording(id)
            await resolved(UserNotice.recordingTooShort(id).id)
        case .discardTooShort(let id):
            try await ports.queue.delete(id)
            await resolved(UserNotice.recordingTooShort(id).id)
        case .recoverInterrupted(let id):
            try await ports.meetings.recover(id)
            await resolved(UserNotice.interruptedRecordingFound(id).id)
        case .discardInterrupted(let id):
            try await ports.meetings.discard(id)
            await resolved(UserNotice.interruptedRecordingFound(id).id)
        case .openPrivacySettings:
            break   // The app opens System Settings itself.
        }
    }

    /// The prompt is answered: drop it from the band and withdraw its system notification (M8).
    private func resolved(_ id: String) async {
        noticeWithdrawn(id: id)
        await withdrawNotice?(id)
    }

    /// Overwrite prompts follow the queue state, not only posted notices, so a relaunch or a denied notification
    /// still shows the band (I1): every job awaiting confirmation has a prompt, and a prompt whose job no longer
    /// waits is dropped (and its notification withdrawn).
    private func syncOverwritePrompts() {
        let awaiting = queue.items.filter(\.awaitingConfirmation).map { MeetingID(rawValue: $0.meetingID) }
        let awaitingIDs = Set(awaiting.map { UserNotice.overwriteConfirmation($0).id })
        var stale: [String] = []
        prompts.removeAll { p in
            guard case .overwriteConfirmation = p, !awaitingIDs.contains(p.id) else { return false }
            stale.append(p.id)
            return true
        }
        for id in awaiting where !prompts.contains(where: { $0.id == UserNotice.overwriteConfirmation(id).id }) {
            prompts.append(.overwriteConfirmation(id))
        }
        if let withdraw = withdrawNotice {
            for id in stale { Task { await withdraw(id) } }
        }
    }

    /// Too-short prompts follow the rows the same way: every `.tooShort` row has a prompt, and a prompt whose row is
    /// gone or no longer too short is dropped (and its notification withdrawn).
    private func syncTooShortPrompts() {
        let tooShort = meetings.filter { $0.state == .tooShort }.map { MeetingID(rawValue: $0.id) }
        let tooShortIDs = Set(tooShort.map { UserNotice.recordingTooShort($0).id })
        var stale: [String] = []
        prompts.removeAll { p in
            guard case .recordingTooShort = p, !tooShortIDs.contains(p.id) else { return false }
            stale.append(p.id)
            return true
        }
        for id in tooShort where !prompts.contains(where: { $0.id == UserNotice.recordingTooShort(id).id }) {
            prompts.append(.recordingTooShort(id))
        }
        if let withdraw = withdrawNotice {
            for id in stale { Task { await withdraw(id) } }
        }
    }

    /// After every `meetings` update: too-short prompts, and a failed or transcript-only meeting no longer auto-selects.
    private func meetingsChanged() {
        syncTooShortPrompts()
        let ended = Set(meetings.filter { $0.state == .failed || $0.state == .transcriptOnly }.map(\.id))
        recordedThisSession = recordedThisSession.filter { !ended.contains($0.rawValue) }
    }

    // MARK: - Streams

    private func consume<Element: Sendable>(_ stream: AsyncStream<Element>, _ body: @Sendable (Element) async -> Void) async {
        subscribed += 1
        for await element in stream {
            await body(element)
            applied += 1
        }
    }

    private nonisolated func every(_ interval: Duration, _ body: @Sendable () async -> Void) async {
        while true {
            do { try await Task.sleep(for: interval) } catch { return }
            await body()
        }
    }

    private func apply(_ s: RecorderSnapshot) async {
        recorder = s
        // A loss band is about the recording under way; afterwards the meeting's row and note say it.
        if s.state == .idle { prompts.removeAll { if case .recordingLoss = $0 { true } else { false } } }
        await updateElapsed()
    }

    private func updateElapsed() async {
        let s = recorder
        guard [.recording, .paused, .grace].contains(s.state), let meetingID = s.meetingID else {
            elapsedSeconds = nil
            inputLevel = nil
            liveSummaryUpdatedText = nil
            return
        }
        updateLiveSummaryAge(meetingID)
        let levels = await ports.recorder.levels()
        // A muted microphone is quiet on purpose: 「音を拾えていません」 is not said then.
        inputLevel = levelTracker.observe(levels, recording: recorder.state == .recording && !recorder.micMuted)
        if let t = await ports.recorder.elapsed() {
            elapsedSeconds = max(0, Int(t.seconds))
        } else {
            elapsedSeconds = s.startedAt.map { max(0, Int(now().timeIntervalSince($0))) }
        }
    }

    private func apply(_ e: RecordingEvent) async {
        switch e {
        case .started(let id):
            live.reset()
            liveTranslations = [:]
            liveSummaryTranslation = nil
            diskWarning = nil
            levelTracker = InputLevelTracker()
            recordedThisSession.insert(id)
            await loadQuestions(.meeting(id))
            await refresh()
        case .diskSpaceLow:
            diskWarning = "ディスクの空きが 1GB を切りました"
        case .stopped(let m, let reason):
            if reason == .diskFull { diskWarning = "ディスクの空きが 500MB を切ったため録音を停止しました" }
            showStoppedBand(m)
            await refresh()
        default:
            break
        }
    }

    /// Shows the band for `bandDuration`, and selects the stopped meeting even when another one is selected (GUI #8),
    /// unless the open editor has unsaved edits. A too-short or failed recording gets no band: its own band (作る /
    /// 削除, or the failure) already says what happened, and the green one vanishing above it would shift its buttons.
    private func showStoppedBand(_ m: Manifest) {
        if selectedMeetingID == nil || !hasUnsavedEdits() { selectedMeetingID = m.id }
        guard m.status != .tooShort, m.status != .failed else {
            stoppedBand = nil
            return
        }
        let band = StoppedBand(id: m.id, seconds: Int(m.duration ?? 0))
        stoppedBand = band
        let duration = bandDuration
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, self.stoppedBand?.id == band.id else { return }
            self.stoppedBand = nil
        }
    }

    private func applyModel(_ model: Readiness.Model) { readiness.model = model }

    private func apply(_ status: QueueStatus) async {
        queue = status
        syncOverwritePrompts()
        let key = Self.key(status)
        guard key != queueKey else { return }
        queueKey = key
        await reloadMeetings()
    }

    private func applyLive(_ snapshot: [Utterance]) { live.update(snapshot) }

    private func applyQuestions(_ u: LiveQuestionsUpdate) { questionLists[u.scope] = u.items }

    private func applyTranslation(_ u: TranslationUpdate) {
        switch u {
        case .job(let id, let state, let revision):
            translationJobs[id] = state
            if translationRevisions[id] != revision { translationRevisions[id] = revision }
        case .live(let id, let line):
            // Only the recording meeting's lines are kept (a late line of an earlier meeting is dropped).
            guard recorder.meetingID == id else { return }
            liveTranslations[line.key] = line
        case .liveSummary(let id, let document):
            guard recorder.meetingID == id else { return }
            liveSummaryTranslation = document
        }
    }

    /// Kept per meeting: a late update of an earlier meeting never reaches the recording one's age line.
    private func applySuggestions(_ u: SuggestionUpdate) { suggestionUpdates[u.meetingID] = u }

    private func applyLiveSummary(_ u: LiveSummaryUpdate) {
        liveSummaries[u.meetingID] = u
        let s = recorder
        guard [.recording, .paused, .grace].contains(s.state), let id = s.meetingID else {
            liveSummaryUpdatedText = nil
            return
        }
        updateLiveSummaryAge(id)
    }

    private func updateLiveSummaryAge(_ id: MeetingID) {
        liveSummaryUpdatedText = liveSummaries[id]?.state?.updatedAt.map {
            LiveSummaryPresentation.updatedText(updatedAt: $0, now: now())
        }
    }

    /// A failed run is kept (one per name and meeting) until the same automation succeeds for that meeting.
    /// Skips (`already_ran`) change nothing.
    private func apply(_ record: AutomationRunRecord) {
        guard record.skippedReason == nil else { return }
        automationFailures.removeAll { $0.name == record.name && $0.meetingID == record.meetingID }
        if !record.succeeded { automationFailures.append(record) }
    }

    /// Rows change only with these fields, not with progress (ruling X20).
    private static func key(_ status: QueueStatus) -> [String] {
        status.items.map { "\($0.meetingID)\u{1F}\($0.state)\u{1F}\($0.stage)\u{1F}\($0.awaitingConfirmation)" }.sorted()
    }
}
