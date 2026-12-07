import Foundation

public enum MenuItem: Equatable, Sendable {
    case status(String), startRecording(shortcut: KeyCombo?), stop(shortcut: KeyCombo?), pause(shortcut: KeyCombo?), resume, bookmark, cancelCountdown, language(current: Language), openWindow
    /// 「マイクをミュート」 / 「マイクのミュートを解除」: the microphone only, system audio is recorded as usual.
    case muteMicrophone(shortcut: KeyCombo?), unmuteMicrophone(shortcut: KeyCombo?)
    case openLatestMinutes(enabled: Bool), minutesMissing(MeetingID, label: String), automationFailed(name: String, meetingID: MeetingID)
    /// A readiness problem that blocks minutes; choosing it opens the place to fix it.
    case readinessIssue(ReadinessRow.Item, title: String)
    /// 「アップデートして再起動（x.y.z）」: an update is downloaded and checked, waiting for a quiet moment.
    case installUpdate(version: String)
    /// 「⚠ 手動での更新が必要…」: opens the General settings, which say why.
    case updateNeedsManual
    case settings, quit
}

/// What the menu bar shows for one moment. Pure: the caller passes every input, including `now`.
public struct MenuBarPresentation: Equatable, Sendable {
    public var symbol: String
    /// The elapsed time next to the symbol; only while recording, paused or in the grace period.
    public var title: String?
    public var items: [MenuItem]

    public init(symbol: String, title: String?, items: [MenuItem]) {
        self.symbol = symbol
        self.title = title
        self.items = items
    }

    /// - Parameter elapsedSeconds: the meeting timeline position from `RecorderPort.elapsed()` (ruling X25); it keeps
    ///   counting while paused (§5.4).
    public static func make(recorder: RecorderSnapshot, elapsedSeconds: Int?, queue: QueueStatus, readiness: Readiness,
                            latestMinutesAvailable: Bool, rows: [MeetingRow], automationFailures: [AutomationRunRecord],
                            shortcuts: Shortcuts = Shortcuts(), update: MenuItem? = nil,
                            recordingLoss: [UserNotice] = [], now: Date,
                            timeZone: TimeZone = .current) -> MenuBarPresentation {
        var items: [MenuItem] = []
        let starting = recorder.state == .recording && recorder.meetingID == nil
        if let line = statusLine(recorder, now: now) { items.append(.status(line)) }
        // A track that is not being recorded (`UserNotice.recordingLoss`, while its notice is up): said in the menu
        // and on the icon, which is all that is in sight while another app's window is shared.
        let losses: [String] = recorder.state == .idle || recorder.state == .countdown ? [] : recordingLoss.compactMap {
            if case .recordingLoss(let track, let reason) = $0 { RecordingLossCopy.menuLine(track, reason) } else { nil }
        }
        items += losses.map(MenuItem.status)
        // A muted microphone is said in the menu and on the icon for as long as it lasts, so it is not forgotten.
        let inSession = [.recording, .paused, .grace].contains(recorder.state)
        let muted = inSession && recorder.micMuted
        if muted { items.append(.status(micMutedLine)) }

        let bindings = ShortcutBindings(shortcuts)
        let toggle = bindings.combo(for: .toggleRecording), pause = bindings.combo(for: .togglePause)
        let muteCombo = bindings.combo(for: .toggleMicMute)
        let mute: MenuItem = muted ? .unmuteMicrophone(shortcut: muteCombo) : .muteMicrophone(shortcut: muteCombo)
        switch recorder.state {
        case .idle, .countdown: items.append(.startRecording(shortcut: toggle))
        case .recording: items += [.stop(shortcut: toggle), .pause(shortcut: pause), mute, .bookmark]
        case .paused: items += [.stop(shortcut: toggle), .resume, mute, .bookmark]
        case .grace: items += [.stop(shortcut: toggle), mute, .bookmark]
        }
        if recorder.canCancelCountdown { items.append(.cancelCountdown) }
        if [.recording, .paused, .grace].contains(recorder.state) { items.append(.language(current: recorder.language)) }

        items += queue.items.compactMap(queueLine).map(MenuItem.status)
        items += rows.filter { $0.state == .transcriptOnly }.map {
            .minutesMissing(MeetingID(rawValue: $0.id), label: "議事録 未生成: \(shortDate($0.startedAt, timeZone: timeZone))")
        }
        items += automationFailures.map { .automationFailed(name: $0.name, meetingID: MeetingID(rawValue: $0.meetingID)) }
        items += readinessIssues(readiness)
        if let update { items.append(update) }
        items += [.openWindow, .openLatestMinutes(enabled: latestMinutesAvailable), .settings, .quit]

        let title: String? = switch recorder.state {
        case .recording, .paused, .grace: starting ? nil : elapsedSeconds.map(clock)
        case .idle, .countdown: nil
        }
        return MenuBarPresentation(symbol: losses.isEmpty ? symbol(recorder.state, micMuted: muted, queue: queue) : lossSymbol,
                                   title: title, items: items)
    }

    /// ⚠ items for what stops minutes: the output folder first, then Claude Code. The model never makes one, since
    /// Apple speech recognition stands in while whisper is missing.
    public static func readinessIssues(_ r: Readiness) -> [MenuItem] {
        var items: [MenuItem] = []
        if !r.outputFolder.available {
            items.append(.readinessIssue(.outputFolder, title: r.outputFolder.path.isEmpty
                ? "⚠ 保存先を作れませんでした — 設定を開く…" : "⚠ 保存先が見つかりません — 設定を開く…"))
        }
        if !r.claude.found { items.append(.readinessIssue(.claude, title: "⚠ 議事録の作成に Claude Code が要ります…")) }
        return items
    }

    /// The queue line for one job, or nil for a finished job (ruling X15).
    public static func queueLine(_ item: QueueItemDTO) -> String? {
        if item.state == JobState.done.rawValue { return nil }
        if item.state == JobState.failed.rawValue { return "失敗" }
        if item.notBefore != nil { return "再試行待ち" }
        if item.awaitingConfirmation { return "上書きの確認待ち" }
        return item.label.isEmpty ? MeetingListBuilder.waitingLabel : item.label
    }

    /// Seconds left until `deadline`, rounded up, never below zero.
    public static func secondsRemaining(_ deadline: Date?, now: Date) -> Int {
        guard let deadline else { return 0 }
        return max(0, Int(deadline.timeIntervalSince(now).rounded(.up)))
    }

    /// `m:ss` under an hour, `h:mm:ss` from an hour.
    public static func clock(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private static func statusLine(_ r: RecorderSnapshot, now: Date) -> String? {
        switch r.state {
        case .idle: nil
        case .countdown: "\(r.deviceName ?? "機材")が接続されました。\(secondsRemaining(r.deadline, now: now)) 秒後に録音を始めます"
        case .recording: r.meetingID == nil ? "開始中…" : nil
        case .paused: "一時停止中"
        case .grace: Banner.grace(seconds: secondsRemaining(r.deadline, now: now))
        }
    }

    /// The icon while a track is not being recorded.
    public static let lossSymbol = "exclamationmark.triangle"
    /// The icon while recording with the microphone muted in AutoNote.
    public static let micMutedSymbol = "mic.slash"
    /// The menu's line (and the window band's words) while the microphone is muted in AutoNote.
    public static let micMutedLine = "マイクをミュート中（自分の声は録音されません）"

    private static func symbol(_ state: RecorderState, micMuted: Bool, queue: QueueStatus) -> String {
        switch state {
        case .idle: queue.items.contains { $0.state == JobState.running.rawValue } ? "hourglass" : "waveform"
        case .countdown: "waveform"
        case .recording, .grace: micMuted ? micMutedSymbol : "record.circle"
        case .paused: "pause.circle"
        }
    }

    private static func shortDate(_ date: Date, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "MM/dd HH:mm"
        return f.string(from: date)
    }
}
