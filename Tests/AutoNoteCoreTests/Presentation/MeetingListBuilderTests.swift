import Testing
import Foundation
import AutoNoteCore
import AutoNoteTestSupport

@Suite struct MeetingListBuilderTests {
    let folder = URL(filePath: "/tmp/Vault/Meetings", directoryHint: .isDirectory)

    func entry(_ id: String, date: String = "2026-10-24", start: String = "14:00", title: String = "定例",
               status: String = "minutes_generated", linkPath: String = "2026/2026-10-24_1400_定例") -> IndexEntry {
        IndexEntry(meetingID: MeetingID(rawValue: id), date: date, start: start, title: title, durationMinutes: 62,
                   firstLine: "リリースは来週", status: status, linkPath: linkPath)
    }

    func manifest(_ id: String, status: MeetingStatus, title: String? = nil, start: Date = Samples.start) -> Manifest {
        var m = Samples.manifest
        m.id = MeetingID(rawValue: id)
        m.status = status
        m.title = title
        m.startedAt = start
        return m
    }

    @Test func indexOnlyEntryAppears() throws {
        let rows = MeetingListBuilder.build(index: [entry("20261024-1400-a1b2")], manifests: [], queue: .empty,
                                            outputFolder: folder, timeZone: Samples.tokyo)
        let row = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(row.state == .minutesGenerated)
        #expect(row.filePath == "/tmp/Vault/Meetings/2026/2026-10-24_1400_定例.md")
        #expect(row.startedAt == Samples.start)  // 2026-10-24 14:00 in Tokyo
        #expect(row.durationMinutes == 62)
        #expect(row.summaryFirstLine == "リリースは来週")
    }

    @Test func meetingsMergedIntoAnotherAreLeftOut() throws {
        // A source of `autonote merge` stays on disk but not in the list, even while its note is still indexed.
        var source = manifest("20261024-1400-0001", status: .transcriptOnly)
        source.mergedInto = MeetingID(rawValue: "20261024-1400-c0de")
        var combined = manifest("20261024-1400-c0de", status: .recorded)
        combined.mergedFrom = [source.id]
        let rows = MeetingListBuilder.build(index: [entry("20261024-1400-0001")], manifests: [source, combined],
                                            queue: .empty, outputFolder: folder, timeZone: Samples.tokyo)
        #expect(rows.map(\.id) == ["20261024-1400-c0de"])
    }

    @Test func durationSecondsFromManifest() throws {
        var m = manifest("20261024-1400-a1b2", status: .recording)
        m.endedAt = m.startedAt + 32.7   // duration 32.7 s
        let rows = MeetingListBuilder.build(index: [entry("20261023-0900-c3d4", date: "2026-10-23", start: "09:00")], manifests: [m],
                                            queue: .empty, outputFolder: folder, timeZone: Samples.tokyo)
        #expect(rows.first { $0.id == "20261024-1400-a1b2" }?.durationSeconds == 32)
        let indexOnly = try #require(rows.first { $0.id == "20261023-0900-c3d4" })
        #expect(indexOnly.durationSeconds == nil)
    }

    @Test func manifestOnlyRecordingAppears() throws {
        let rows = MeetingListBuilder.build(index: [], manifests: [manifest("20261024-1400-a1b2", status: .recording)],
                                            queue: .empty, outputFolder: folder)
        let row = try #require(rows.first)
        #expect(row.state == .recording)
        #expect(row.title == "（無題）")
        #expect(row.filePath == nil)
    }

    @Test func noteOutsideOutputFolderKeepsTitleAndPath() throws {
        // 保存先を変えたあと: 今の保存先に無い会議は、最後に書いた議事録のタイトルとパスを使う（ファイルがある間だけ）
        var m = manifest("20261024-1400-a1b2", status: .minutesGenerated)
        m.notePath = "/Users/u/Documents/AutoNote/2026/2026-10-24_1400_定例.md"
        m.noteTitle = "定例"
        let kept = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: folder,
                                                         fileExists: { _ in true }).first)
        #expect(kept.title == "定例")
        #expect(kept.filePath == m.notePath)
        let gone = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: folder,
                                                         fileExists: { _ in false }).first)
        #expect(gone.filePath == nil)
        // The output folder's own note wins.
        let indexed = try #require(MeetingListBuilder.build(index: [entry("20261024-1400-a1b2", title: "Vault のタイトル")],
                                                            manifests: [m], queue: .empty, outputFolder: folder,
                                                            fileExists: { _ in true }).first)
        #expect(indexed.title == "Vault のタイトル")
        #expect(indexed.filePath == "/tmp/Vault/Meetings/2026/2026-10-24_1400_定例.md")
    }

    @Test func indexTitleWins() throws {
        let rows = MeetingListBuilder.build(index: [entry("20261024-1400-a1b2", title: "Vault のタイトル")],
                                            manifests: [manifest("20261024-1400-a1b2", status: .minutesGenerated, title: "manifest のタイトル")],
                                            queue: .empty, outputFolder: folder)
        #expect(rows.count == 1)
        #expect(rows.first?.title == "Vault のタイトル")
    }

    @Test func runningJobOverridesState() throws {
        let queue = QueueStatus(items: [QueueItemDTO(meetingID: "20261024-1400-a1b2", stage: "transcribe", state: "running",
                                                     progress: 0.42, label: StageLabel.text(stage: "transcribe", progress: 0.42))],
                                pausedForRecording: false)
        let rows = MeetingListBuilder.build(index: [entry("20261024-1400-a1b2")],
                                            manifests: [manifest("20261024-1400-a1b2", status: .minutesGenerated)],
                                            queue: queue, outputFolder: folder)
        #expect(rows.first?.state == .processing)
        #expect(rows.first?.progressLabel == "文字起こし中 42%")
    }

    @Test func indexStatusMapping() {
        let rows = MeetingListBuilder.build(index: [
            entry("20261024-1400-0001", status: "transcript_only"),
            entry("20261024-1400-0002", status: "failed"),
            entry("20261024-1400-0003", status: "minutes_generated"),
            entry("20261024-1400-0004", status: "something_else"),
        ], manifests: [], queue: .empty, outputFolder: folder)
        let states = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.state) })
        #expect(states["20261024-1400-0001"] == .transcriptOnly)
        #expect(states["20261024-1400-0002"] == .failed)
        #expect(states["20261024-1400-0003"] == .minutesGenerated)
        #expect(states["20261024-1400-0004"] == .minutesGenerated)
    }

    @Test func tooShortAndSilenceWarning() throws {
        var m = manifest("20261024-1400-a1b2", status: .tooShort)
        m.silenceWarning = true
        let row = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: nil).first)
        #expect(row.state == .tooShort)
        #expect(row.silenceWarning)
        #expect(row.audioLossLabel == nil && row.audioLossHelp == nil)
    }

    /// Lost audio is its own line on the row (which track, how long), apart from the silence mark.
    @Test func aLossyRecordingSaysWhichTrackAndHowLong() throws {
        var m = manifest("20261024-1400-a1b2", status: .recorded)
        m.audioLoss = [TrackLoss(track: .system, seconds: 720, sourceFailed: false)]
        let row = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: nil).first)
        #expect(row.audioLossLabel == "録音の欠損の可能性: システム音声 約 12 分")
        #expect(row.audioLossHelp == AudioLossPresentation.help(m.audioLoss))
        #expect(row.audioLossHelp?.hasPrefix("システム音声（相手の声）が約 12 分、") == true)
        #expect(!row.silenceWarning)
        // An older client's row (no such key) still decodes, and a row without a loss does not send the key.
        let json = String(decoding: try AutoNoteJSON.compactEncoder().encode(MeetingRow(id: "x")), as: UTF8.self)
        #expect(!json.contains("audio_loss_label") && !json.contains("audio_loss_help") && !json.contains("mic_silent_label"))
        #expect(row.micSilentLabel == nil)
        // A microphone that was all zeros for long: its own, weaker line, and no loss.
        m.audioLoss = nil
        m.endedAt = m.startedAt.addingTimeInterval(4140)
        m.audioHealth = [TrackHealth(track: .mic, noCallbackSeconds: 0, zeroSeconds: 1186, restarts: 0, callbacks: 1, droppedFrames: 0)]
        let silent = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: nil, now: Self.soon(m)).first)
        #expect(silent.micSilentLabel == "マイクが約 20 分、完全な無音でした（ミュートしていたなら問題ありません）")
        #expect(silent.audioLossLabel == nil)
        #expect(silent.micSilentNotice == silent.micSilentLabel && !json.contains("mic_silent_seen"))
        // Put away: the list says nothing, the fact stays on the row.
        let seen = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: nil,
                                                         micSilenceSeen: { $0 == m.id }, now: Self.soon(m)).first)
        #expect(seen.micSilentNotice == nil && seen.micSilentSeen == true && seen.micSilentLabel == silent.micSilentLabel)
        #expect(try AutoNoteJSON.decoder().decode(MeetingRow.self, from: Data(json.utf8)).audioLossLabel == nil)
    }

    /// A recording that kept its longest silence is judged by it: a headset's short silences add up to many minutes
    /// in an ordinary meeting and say nothing; one long silence says how long, and is put away like before.
    @Test func theSilenceLineFollowsTheLongestSilenceOfTheMicrophone() throws {
        var m = manifest("20261024-1400-a1b2", status: .recorded)
        m.endedAt = m.startedAt.addingTimeInterval(3000)
        m.audioHealth = [TrackHealth(track: .mic, noCallbackSeconds: 0, zeroSeconds: 995, restarts: 46, callbacks: 1,
                                     droppedFrames: 0, longestSilenceSeconds: 12)]
        var asked = 0
        let ordinary = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: nil,
                                                             micSilenceSeen: { _ in asked += 1; return false }, now: Self.soon(m)).first)
        #expect(ordinary.micSilentLabel == nil && ordinary.micSilentNotice == nil && ordinary.micSilentSeen == nil)
        #expect(asked == 0)   // the marker is not even looked at
        m.audioHealth?[0].longestSilenceSeconds = 600
        let silent = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: nil, now: Self.soon(m)).first)
        #expect(silent.micSilentNotice == "マイクが約 10 分続けて完全な無音でした（ミュートしていたなら問題ありません）")
        let seen = try #require(MeetingListBuilder.build(index: [], manifests: [m], queue: .empty, outputFolder: nil,
                                                         micSilenceSeen: { $0 == m.id }, now: Self.soon(m)).first)
        #expect(seen.micSilentNotice == nil && seen.micSilentSeen == true && seen.micSilentLabel == silent.micSilentLabel)
    }

    /// Just after the stop, when the list is looked at.
    static func soon(_ m: Manifest) -> Date { (m.endedAt ?? m.startedAt).addingTimeInterval(60) }

    /// The silence line is for the meeting just recorded: 24 hours from the recording's start it is no longer said,
    /// whichever rule found it (the longest silence, or the sum on a recording made before that count), and on a
    /// combined meeting from the start of its first part. The marker of a line put away is not looked at then.
    @Test func theSilenceLineGoesADayAfterTheRecordingStarted() throws {
        var current = manifest("20261024-1400-a1b2", status: .minutesGenerated)
        current.endedAt = current.startedAt.addingTimeInterval(3000)
        current.audioHealth = [TrackHealth(track: .mic, noCallbackSeconds: 0, zeroSeconds: 2950, restarts: 3, callbacks: 1,
                                           droppedFrames: 0, longestSilenceSeconds: 2900)]
        var older = manifest("20261024-1000-c3d4", status: .minutesGenerated, start: Samples.start.addingTimeInterval(-4 * 3600))
        older.endedAt = older.startedAt.addingTimeInterval(3600)
        older.audioHealth = [TrackHealth(track: .mic, noCallbackSeconds: 0, zeroSeconds: 995, restarts: 46, callbacks: 1, droppedFrames: 0)]
        var combined = manifest("20261024-0800-e5f6", status: .minutesGenerated, start: Samples.start.addingTimeInterval(-6 * 3600))
        combined.mergedFrom = [MeetingID(rawValue: "20261024-0800-0001"), MeetingID(rawValue: "20261024-0900-0002")]
        combined.endedAt = combined.startedAt.addingTimeInterval(7200)
        combined.audioHealth = [TrackHealth(track: .mic, noCallbackSeconds: 0, zeroSeconds: 600, restarts: 0, callbacks: 1, droppedFrames: 0)]
        let day = AudioLossPresentation.micSilentShownFor
        #expect(day == 24 * 3600)
        func notices(at now: Date) -> [String: String] {
            var asked: [MeetingID] = []
            let rows = MeetingListBuilder.build(index: [], manifests: [current, older, combined], queue: .empty, outputFolder: nil,
                                                micSilenceSeen: { asked.append($0); return false }, now: now)
            #expect(Set(asked) == Set(rows.compactMap { $0.micSilentLabel == nil ? nil : MeetingID(rawValue: $0.id) }))
            return Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.micSilentNotice.map { (row.id, $0) } })
        }
        // Each one up to a second before its 24 hours, none from them on; the rest of the row stays.
        #expect(notices(at: current.startedAt.addingTimeInterval(day - 1))[current.id.rawValue]
                == "マイクが約 48 分続けて完全な無音でした（ミュートしていたなら問題ありません）")
        #expect(notices(at: current.startedAt.addingTimeInterval(day))[current.id.rawValue] == nil)
        #expect(notices(at: older.startedAt.addingTimeInterval(day - 1))[older.id.rawValue]
                == "マイクが約 17 分、完全な無音でした（ミュートしていたなら問題ありません）")
        #expect(notices(at: older.startedAt.addingTimeInterval(day))[older.id.rawValue] == nil)
        #expect(notices(at: combined.startedAt.addingTimeInterval(day - 1)).keys.contains(combined.id.rawValue))
        let afterCombined = notices(at: combined.startedAt.addingTimeInterval(day))
        #expect(afterCombined[combined.id.rawValue] == nil && afterCombined.count == 2)   // the other two started later
        #expect(notices(at: current.startedAt.addingTimeInterval(day)).isEmpty)
        let late = try #require(MeetingListBuilder.build(index: [], manifests: [current], queue: .empty, outputFolder: nil,
                                                         now: current.startedAt.addingTimeInterval(3 * day)).first)
        #expect(late.micSilentLabel == nil && late.micSilentSeen == nil && late.state == .minutesGenerated)
    }

    /// X28: in-flight manifest statuses become `.processing`, labelled from the queue or "処理待ち".
    @Test func processingStatusesFromManifest() {
        let rows = MeetingListBuilder.build(index: [], manifests: [
            manifest("20261024-1400-0001", status: .recorded),
            manifest("20261024-1400-0002", status: .generating),
        ], queue: QueueStatus(items: [QueueItemDTO(meetingID: "20261024-1400-0002", stage: "summarize", state: "pending",
                                                    label: "議事録生成中")], pausedForRecording: false),
           outputFolder: nil)
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        #expect(byID["20261024-1400-0001"]?.state == .processing)
        #expect(byID["20261024-1400-0001"]?.progressLabel == "処理待ち")
        #expect(byID["20261024-1400-0002"]?.state == .processing)
        #expect(byID["20261024-1400-0002"]?.progressLabel == "議事録生成中")
    }

    @Test func newestFirstAndSinceFilter() throws {
        let rows = MeetingListBuilder.build(index: [
            entry("20260930-0900-0001", date: "2026-09-30", start: "23:59", linkPath: "a"),
            entry("20261001-0000-0002", date: "2026-10-01", start: "00:00", linkPath: "b"),
            entry("20261024-1400-0003", date: "2026-10-24", start: "14:00", linkPath: "c"),
        ], manifests: [], queue: .empty, outputFolder: folder, timeZone: Samples.tokyo)
        #expect(rows.map(\.id) == ["20261024-1400-0003", "20261001-0000-0002", "20260930-0900-0001"])

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Samples.tokyo
        let filtered = try MeetingListBuilder.filter(rows, since: "2026-10-01", calendar: calendar)
        #expect(filtered.map(\.id) == ["20261024-1400-0003", "20261001-0000-0002"])
        #expect(throws: AppCommandError.invalid("日付は YYYY-MM-DD で指定してください: 10/01")) {
            try MeetingListBuilder.filter(rows, since: "10/01", calendar: calendar)
        }
    }
}
