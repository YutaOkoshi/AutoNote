import Testing
import Foundation
import Synchronization
@testable import AutoNoteCore

extension ISO8601DateFormatter {
    static var withFraction: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }
}

@Suite struct AudioSummaryTests {
    /// The latest recording of `audio.log` as 0.8.7 writes it (shortened), after an earlier one.
    static let log = """
    2026-12-14T18:40:00.000+09:00 N [RecordingSession] 20261214-1840-aaaa: recording starting; machine: Mac1,1, macOS 27.2, AutoNote 0.8.6; meeting apps running: none
    2026-12-14T18:40:10.000+09:00 N [MicrophoneSource] mic rebuild #1 (old recording) in=builtin
    2026-12-14T18:54:56.477+09:00 N [App] meeting apps running: none
    2026-12-14T18:54:57.930+09:00 N [RecordingSession] 20261214-1854-f025: recording starting; machine: Mac17,13 (Apple M5 Pro, 64 GB), macOS Version 27.2.1 (Build 26B8132), AutoNote 0.8.7, Zoom 7.2.5 (90525); meeting apps running: none
    2026-12-14T18:54:57.931+09:00 N [AudioRoute] 20261214-1854-f025: route at recording start in=bluetooth/16000Hz/1ch/idle out=bluetooth/44100Hz/2ch/running
    2026-12-14T18:54:57.957+09:00 N [AudioTrace] call AudioDeviceStart [bluetooth input hold #111] -> status=0 in 15.7 ms
    2026-12-14T18:54:57.958+09:00 N [MicrophoneSource] mic input hold started (bluetooth input kept open for the recording) in=bluetooth/16000Hz/1ch/running out=bluetooth/44100Hz/2ch/running
    2026-12-14T18:54:57.959+09:00 N [MicrophoneSource] mic engine: HAL IOProc (bluetooth input)
    2026-12-14T18:54:57.969+09:00 N [AudioTrace] call AudioDeviceStart [microphone #111] -> status=0 in 0.2 ms
    2026-12-14T18:54:57.970+09:00 N [AudioRoute]     #111 "Someone's Headset" bluetooth in=1ch out=0ch 16000Hz idle uid=A8-F5-E1-CC-28-4C:input by "Apple Inc."
    2026-12-14T18:54:57.971+09:00 N [MicrophoneSource] mic engine started (16000 Hz 1 ch; input hold: on, so 2 users of the input from AutoNote) in=bluetooth/16000Hz/1ch/running
    2026-12-14T18:55:00.990+09:00 N [MicrophoneSource] mic input hold released
    2026-12-14T18:55:01.000+09:00 N [MicrophoneSource] mic input hold parked after 3.0 s of input: the engine keeps the bluetooth input open (1 IOProc on the input)
    2026-12-14T18:55:20.000+09:00 N [App] meeting app launched: us.zoom.xos pid 4242
    2026-12-14T18:55:30.000+09:00 N [AudioRoute] 20261214-1854-f025: process opened audio: us.zoom.xos pid 4242 open, not running on #111
    2026-12-14T18:55:30.500+09:00 N [AudioRoute] 20261214-1854-f025: process changed: com.example.recorder pid 77 running input on #111 (was: com.example.recorder pid 77 open, not running)
    2026-12-14T18:55:30.550+09:00 N [AudioRoute] 20261214-1854-f025: process changed: us.zoom.xos pid 4242 running output on #222 (was: us.zoom.xos pid 4242 open, not running on #222)
    2026-12-14T18:55:30.600+09:00 N [AudioRoute] 20261214-1854-f025: process changed: com.yutaokoshi.autonote pid 1 running input on #111 (was: com.yutaokoshi.autonote pid 1 open, not running)
    2026-12-14T18:55:31.000+09:00 E [AudioTrace] SLOW call read audio state -> ok in 460.0 ms
    2026-12-14T18:56:00.000+09:00 N [devices] recording -> idle on manualStop (origin: cli, stop: manual, meeting: 20261214-1854-f025)
    """

    /// A `log show` line for a time written in Japan's time zone, as `log show` writes it: in the Mac's own zone.
    static func sys(_ jst: String, _ rest: String) -> String {
        let date = ISO8601DateFormatter.withFraction.date(from: "2026-12-14T\(jst)+09:00")!
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f.string(from: date) + " " + rest
    }

    /// The clock `log show` would print for a time in Japan's time zone.
    static func c(_ jst: String) -> String { String(sys(jst + ".000", "").dropFirst(11).prefix(8)) }

    @Test func summarizesTheLatestRecordingOnly() {
        let text = AudioSummary.render(logText: Self.log, scan: AudioSummary.SystemScan())
        #expect(text.contains("録音 20261214-1854-f025: 開始 18:54:57、停止 18:56:00"))
        #expect(text.contains("Mac17,13"))
        #expect(!text.contains("old recording"))
        #expect(text.contains("通話用 HFP と見られる"))
        #expect(text.contains("マイクのエンジン: HAL IOProc"))
        #expect(text.contains("IOProc の本数: 18:54:57 2 本（保持と取り込み） → 18:55:00 1 本（保持を外した） → 18:56:00 0 本（録音の停止）"))
        #expect(text.contains("録音の開始時に動いていた会議アプリ: none"))
        #expect(text.contains("18:55:20 meeting app launched: us.zoom.xos"))
        #expect(text.contains("us.zoom.xos pid 4242 open, not running on #111"))
        #expect(text.contains("com.example.recorder pid 77 running input"))
        #expect(!text.contains("running output on #222"))      // a change of output alone is left out
        #expect(!text.contains("com.yutaokoshi.autonote pid 1 running input"))
        #expect(text.contains("遅い・戻らない呼び出し: 1 件"))
        #expect(text.contains("マイクの作り直し: 0 回"))
        #expect(text.contains("判定: この録音（18:54:57〜18:56:00）の間に、音声の開始が macOS の中で止まった記録は無い"))
        #expect(text.split(separator: "\n").count <= AudioSummary.maxLines)
    }

    @Test func leavesOutDeviceNamesAndAddresses() {
        let text = AudioSummary.render(logText: Self.log, scan: AudioSummary.SystemScan())
        #expect(!text.contains("Someone"))
        #expect(!text.contains("A8-F5"))
    }

    @Test func namesTheOtherAppsTimeoutsAndHowManyIOProcsAutoNoteHadOpen() {
        let scan = AudioSummary.SystemScan(lines: [
            Self.sys("18:55:40.100", "E  coreaudiod[627:4b0] (CoreAudio) HALS_IOContext_Legacy_Impl::StartIOThread: got an error from starting the IO thread, Error: 0x3C A8-F5-E1-CC-28-4C:input"),
            Self.sys("18:55:40.200", "E  zoom.us[4242:1a] (CoreAudio) HALC_ProxyIOContext::StartAndWaitForState: the server failed to start, Error: 0x3C"),
            Self.sys("18:55:54.100", "E  coreaudiod[627:4b0] (CoreAudio) HALS_IOContext_Legacy_Impl::StartIOThread: got an error from starting the IO thread, Error: 0x3C"),
        ])
        let text = AudioSummary.render(logText: Self.log, scan: scan)
        #expect(text.contains("音声の開始の失敗 3 行（うち 0x3C = 時間切れ 3 行）\(Self.c("18:55:40"))〜\(Self.c("18:55:54"))"))
        #expect(text.contains("coreaudiod 2 行"))
        #expect(text.contains("zoom.us 1 行"))
        #expect(text.contains("IOProc: 1 本のとき 3 行"))     // parked at 18:55:01, before the errors
        #expect(text.contains("開始できなかったアプリ: zoom.us"))
        #expect(text.contains("1 本のときにも失敗している（0.8.7 の対処では止まっていない）"))
        #expect(!text.contains("A8-F5"))
    }

    /// `log` with these lines of the system tap and of the stop put before its last line.
    static func log(tap lines: [String]) -> String {
        var all = log.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let last = all.lastIndex { $0.contains("-> idle on") }!
        all.insert(contentsOf: lines, at: last)
        return all.joined(separator: "\n")
    }
    static let created = "2026-12-14T18:54:58.000+09:00 N [ProcessTapSource] system tap and aggregate created (48000 Hz 2 ch, layout: tapOnly, auto-start: off) in=bluetooth/16000Hz/1ch/running"
    static let createdBy087 = "2026-12-14T18:54:58.000+09:00 N [ProcessTapSource] system tap and aggregate created (48000 Hz 2 ch, layout: tapOnly) in=bluetooth/16000Hz/1ch/running"
    static let firstCallback = "2026-12-14T18:54:58.250+09:00 N [ProcessTapSource] system tap: first callback within 0.3 s of its start"
    static let timeout = AudioSummary.SystemScan(lines: [
        sys("18:55:40.100", "E  coreaudiod[627:4b0] (CoreAudio) StartIOThread: got an error from starting the IO thread, Error: 0x3C"),
    ])

    @Test func saysHowTheSystemTapRan() {
        let health = [
            "2026-12-14T18:55:59.900+09:00 N [RecordingSession] 20261214-1854-f025: mic health: no callbacks 0 s, all zero 1 s, rebuilds 0, callbacks 3100, dropped frames 0",
            "2026-12-14T18:55:59.901+09:00 N [RecordingSession] 20261214-1854-f025: system health: no callbacks 0 s, all zero 40 s, rebuilds 1, callbacks 5800, dropped frames 0, while another process played: all zero 2 s, no callbacks 0 s",
        ]
        let rebuild = "2026-12-14T18:55:35.000+09:00 N [ProcessTapSource] system tap rebuild #1 (only zero samples for 5.0 s while another process plays audio) in=bluetooth"
        let text = AudioSummary.render(logText: Self.log(tap: [Self.created, Self.firstCallback, rebuild] + health), scan: AudioSummary.SystemScan())
        #expect(text.contains("システム音声の tap: auto-start なし、18:54:58 から動いている、作り直し 1 回"))
        #expect(text.contains("マイクの記録: no callbacks 0 s, all zero 1 s, rebuilds 0"))
        #expect(text.contains("システム音声の記録: no callbacks 0 s, all zero 40 s, rebuilds 1"))
    }

    /// Failures while the tap had never started: the cause 0.8.8 removed. Read from a 0.8.7 log too.
    @Test func theVerdictNamesATapThatNeverStarted() {
        let text = AudioSummary.render(logText: Self.log(tap: [Self.createdBy087]), scan: Self.timeout)
        #expect(text.contains("システム音声の tap: auto-start あり（0.8.7 まで）"))
        #expect(text.contains("システム音声の tap が auto-start で"))
        #expect(!text.contains("1 本のときにも失敗している"))
        let warned = AudioSummary.render(logText: Self.log(tap: [
            Self.created,
            "2026-12-14T18:55:20.000+09:00 E [ProcessTapSource] WARN another process has been running input for 5.0 s while this tap has not called back for 22.0 s (it never started): that microphone's start may be waiting behind the tap",
        ]), scan: Self.timeout)
        #expect(warned.contains("auto-start なし、まだ一度も動いていない"))
        #expect(warned.contains("ほかのアプリのマイクの開始を待たせた疑い 1 回（18:55:20）"))
        #expect(warned.contains("システム音声の tap がまだ動いていなかった"))
    }

    @Test func theVerdictRulesTheTapOutWhenItRan() {
        let text = AudioSummary.render(logText: Self.log(tap: [Self.created, Self.firstCallback]), scan: Self.timeout)
        #expect(text.contains("システム音声の tap は動いていた（auto-start ではない、別の原因）"))
    }

    /// The verdict is about the time of the failure, not about the recording as a whole.
    @Test func theVerdictGoesByTheTapAtTheTimeOfTheFailure() {
        func verdict(_ tap: [String]) -> String { AudioSummary.render(logText: Self.log(tap: tap), scan: Self.timeout) }
        // It started only after the failure (18:55:40).
        let late = "2026-12-14T18:55:50.000+09:00 N [ProcessTapSource] system tap: first callback within 52.0 s of its start"
        #expect(verdict([Self.created, late]).contains("システム音声の tap がまだ動いていなかった"))
        // A rebuild made a new tap, which had not started.
        let again = [
            "2026-12-14T18:55:30.000+09:00 N [ProcessTapSource] system tap rebuild #1 (no callbacks for 2.0 s while another process plays audio) in=bluetooth",
            "2026-12-14T18:55:30.010+09:00 N [ProcessTapSource] system tap and aggregate destroyed in=bluetooth",
            "2026-12-14T18:55:30.030+09:00 N [ProcessTapSource] system tap and aggregate created (48000 Hz 2 ch, layout: tapOnly, auto-start: off) in=bluetooth",
        ]
        #expect(verdict([Self.created, Self.firstCallback] + again).contains("システム音声の tap がまだ動いていなかった"))
        // The tap was there and its start never came back.
        let hung = [
            "2026-12-14T18:55:32.000+09:00 N [AudioTrace] call AudioHardwareCreateProcessTap [global stereo tap, excluding com.yutaokoshi.autonote, unmuted] -> status=0 in 3.2 ms",
            "2026-12-14T18:55:42.000+09:00 E [ProcessTapSource] the tap's start did not come back: letting go of the tap from the side",
        ]
        let text = verdict(hung)
        #expect(text.contains("システム音声の tap: 開始が戻らなかった（18:55:42）"))
        #expect(text.contains("システム音声の tap がまだ動いていなかった"))
        // macOS gives up 14 s after the start began: the tap may be gone again by then, let go of after 10 s.
        let gone = [
            "2026-12-14T18:55:25.000+09:00 N [AudioTrace] call AudioHardwareCreateProcessTap [global stereo tap, excluding com.yutaokoshi.autonote, unmuted] -> status=0 in 3.2 ms",
            "2026-12-14T18:55:35.000+09:00 E [ProcessTapSource] the tap's start did not come back: letting go of the tap from the side",
            "2026-12-14T18:55:35.010+09:00 N [ProcessTapSource] system tap destroyed from the side, after its aggregate",
        ]
        #expect(verdict(gone).contains("システム音声の tap がまだ動いていなかった"))
        // A tap that could not be made and was destroyed at once held up nobody.
        let failed = [
            "2026-12-14T18:55:30.000+09:00 N [AudioTrace] call AudioHardwareCreateProcessTap [global stereo tap, excluding com.yutaokoshi.autonote, unmuted] -> status=0 in 3.2 ms",
            "2026-12-14T18:55:30.020+09:00 N [AudioTrace] call AudioHardwareDestroyProcessTap [tap #126] -> status=0 in 1.0 ms",
        ]
        #expect(!verdict(failed).contains("システム音声の tap がまだ動いていなかった"))
        // One that ran and then stopped calling back, as the watch said; and once it called back again.
        let stopped = "2026-12-14T18:55:35.000+09:00 E [ProcessTapSource] WARN another process has been running input for 5.0 s while this tap has not called back for 10.2 s (it had started): that microphone's start may be waiting behind the tap"
        #expect(verdict([Self.created, Self.firstCallback, stopped]).contains("システム音声の tap がまだ動いていなかった"))
        let earlier = stopped.replacingOccurrences(of: "18:55:35", with: "18:55:15")
        let back = "2026-12-14T18:55:20.000+09:00 N [ProcessTapSource] system tap: calling back again"
        #expect(verdict([Self.created, Self.firstCallback, earlier, back]).contains("システム音声の tap は動いていた"))
        // A wait noted at another time does not turn a failure under a running tap into the tap's.
        let warned = "2026-12-14T18:55:20.000+09:00 E [ProcessTapSource] WARN another process has been running input for 5.0 s while this tap has not called back for 22.0 s (it never started): that microphone's start may be waiting behind the tap"
        let ran = "2026-12-14T18:55:25.000+09:00 N [ProcessTapSource] system tap: first callback within 27.0 s of its start"
        #expect(verdict([Self.created, warned, ran]).contains("システム音声の tap は動いていた（auto-start ではない、別の原因）"))
    }

    /// Whether something was playing when the recording started decides what a pass is worth.
    @Test func saysWhoWasPlayingAtTheStart() {
        let state = [
            "2026-12-14T18:54:57.100+09:00 N [AudioRoute]   processes with audio open: 3, running: 2",
            "2026-12-14T18:54:57.100+09:00 N [AudioRoute]     com.example.browser pid 12 running output on #83",
            "2026-12-14T18:54:57.100+09:00 N [AudioRoute]     com.example.recorder pid 13 running input",
            "2026-12-14T18:54:57.100+09:00 N [AudioRoute]     (no bundle id) pid 14 open, not running",
        ]
        #expect(AudioSummary.render(logText: Self.log(tap: state), scan: nil).contains("録音の開始時に音を出していたアプリ: com.example.browser\n"))
        // Other lines get in between (they are written from several queues), and AutoNote itself does not count.
        let mixed = [state[0].replacingOccurrences(of: "open: 3, running: 2", with: "open: 4, running: 3"),
                     "2026-12-14T18:54:57.100+09:00 N [AudioTrace] call AudioDeviceStart [microphone #148] -> status=0 in 0.6 ms",
                     "2026-12-14T18:54:57.100+09:00 N [AudioRoute]     com.yutaokoshi.autonote pid 1 running input+output on #83"] + state[1...]
        #expect(AudioSummary.render(logText: Self.log(tap: mixed), scan: nil).contains("録音の開始時に音を出していたアプリ: com.example.browser\n"))
        // A list that is not all there does not say "nobody".
        #expect(AudioSummary.render(logText: Self.log(tap: [state[0], state[2]]), scan: nil).contains("録音の開始時に音を出していたアプリ: 不明（一覧が途中まで）"))
        let quiet = [state[0].replacingOccurrences(of: "running: 2", with: "running: 1")] + state[2...]
        #expect(AudioSummary.render(logText: Self.log(tap: quiet), scan: nil).contains("録音の開始時に音を出していたアプリ: なし\n"))
    }

    @Test func saysTwoIOProcsWhenTheHoldWasStillOn() {
        let scan = AudioSummary.SystemScan(lines: [
            Self.sys("18:54:59.000", "E  coreaudiod[627:4b0] (CoreAudio) StartIOThread: got an error from starting the IO thread, Error: 0x3C"),
        ])
        #expect(AudioSummary.render(logText: Self.log, scan: scan).contains("IOProc: 2 本のとき 1 行"))
    }

    @Test func saysWhenMacOSsLogCouldNotBeRead() {
        let text = AudioSummary.render(logText: Self.log, scan: AudioSummary.SystemScan(failure: "log: Must be admin to run 'show'"))
        #expect(text.contains("macOS のログ: 読めなかった（log: Must be admin"))
        #expect(text.contains("判定: macOS のログが読めないので"))
        #expect(text.contains("IOProc の本数: 18:54:57 2 本"))     // the timeline is there without macOS's log
    }

    @Test func withoutARecordingSaysSo() {
        let text = AudioSummary.render(logText: "2026-12-14T18:54:56.477+09:00 N [App] AutoNote started\n", scan: nil)
        #expect(text.contains("録音の記録がありません"))
        #expect(AudioSummary.recordingStart("") == nil)
    }

    @Test func runReadsBothLogFilesAndAsksMacOSSinceTheRecordingStarted() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "audio-summary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root)
        try FileManager.default.createDirectory(at: paths.logsDirectory, withIntermediateDirectories: true)
        let lines = Self.log.split(separator: "\n")
        try (lines.prefix(4).joined(separator: "\n") + "\n").write(to: paths.audioLogFile.appendingPathExtension("1"), atomically: true, encoding: .utf8)
        try (lines.dropFirst(4).joined(separator: "\n") + "\n").write(to: paths.audioLogFile, atomically: true, encoding: .utf8)
        final class Runner: DiagnosticsCommandRunning, Sendable {
            let argv = Mutex<[String]>([])
            func run(_ argv: [String], output: URL, timeout: Duration) async -> DiagnosticsCommandResult {
                self.argv.withLock { $0 = argv }
                try? Data("Timestamp               Ty Process[PID:TID]\n".utf8).write(to: output)
                return DiagnosticsCommandResult(exitCode: 0)
            }
        }
        let runner = Runner()
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-14T10:00:00Z"))
        let text = await AudioSummary.run(paths: paths, runner: runner, now: now)
        #expect(text.contains("録音 20261214-1854-f025"))
        let argv = runner.argv.withLock { $0 }
        #expect(argv.prefix(3) == ["/usr/bin/log", "show", "--start"])
        #expect(argv.last == AudioSummary.predicate)
        #expect(text.contains("音声の開始の失敗・時間切れ（0x3C）は無い"))
        #expect(argv.contains("--end"))     // the recording stopped: the query ends a minute after
    }
    @Test func countsRebuildsOncePerRebuildAndSaysWhenOneCameJustBefore() {
        let rebuilds = [
            "2026-12-14T18:55:10.000+09:00 N [MicrophoneSource] mic rebuild #1 (configuration change) in=bluetooth/16000Hz/1ch/running",
            "2026-12-14T18:55:10.000+09:00 N [MicrophoneSource] mic input hold started (bluetooth input kept open for the recording)",
            "2026-12-14T18:55:10.001+09:00 N [MicrophoneSource] mic rebuild #1: input hold taken again before the engine stops (2 IOProcs on the input until the engine runs steadily)",
            "2026-12-14T18:55:10.300+09:00 N [MicrophoneSource] mic rebuild #1 restarted the engine (16000 Hz 1 ch; input hold: on)",
            "2026-12-14T18:55:13.390+09:00 N [MicrophoneSource] mic input hold released",
            "2026-12-14T18:55:13.400+09:00 N [MicrophoneSource] mic input hold parked after 3.0 s of input: the engine keeps the bluetooth input open (1 IOProc on the input)",
            "2026-12-14T18:55:14.000+09:00 N [MicrophoneSource] mic rebuild #2 (no callbacks) in=bluetooth/16000Hz/1ch/running",
            "2026-12-14T18:55:14.001+09:00 N [MicrophoneSource] mic rebuild #2: input hold taken again before the engine stops (2 IOProcs on the input until the engine runs steadily)",
        ].joined(separator: "\n")
        let log = Self.log.replacingOccurrences(of: "2026-12-14T18:55:20.000+09:00 N [App] meeting app launched",
                                                with: rebuilds + "\n2026-12-14T18:55:20.000+09:00 N [App] meeting app launched")
        let scan = AudioSummary.SystemScan(lines: [
            Self.sys("18:55:20.000", "E  coreaudiod[627:4b0] (CoreAudio) HALS_IOContext_Legacy_Impl::StartIOThread: got an error from starting the IO thread, Error: 0x3C"),
        ])
        let text = AudioSummary.render(logText: log, scan: scan)
        #expect(text.contains("マイクの作り直し: 2 回（18:55:10 configuration change, 18:55:14 no callbacks）"))
        #expect(text.contains("IOProc: 2 本のとき 1 行"))
        #expect(text.contains("どのアプリの開始かは macOS のログからは分からない"))
        #expect(text.contains("最初の失敗 \(Self.c("18:55:20")) の 6 秒前にマイクの作り直し（no callbacks）"))
        #expect(text.contains("18:55:10 2 本（作り直し） → 18:55:13 1 本（保持を外した）"))
        #expect(text.contains("HALS_IOContext_Legacy_Impl::StartIOThread got an error from starting the IO thread Error: 0x3C"))
    }

    @Test func judgesOnlyTheRecordingAndCountsWhatCameAfterItsStop() {
        let scan = AudioSummary.SystemScan(lines: [
            Self.sys("18:57:00.000", "E  coreaudiod[627:4b0] (CoreAudio) StartIOThread: got an error from starting the IO thread, Error: 0x3C"),
        ])
        let text = AudioSummary.render(logText: Self.log, scan: scan)
        #expect(text.contains("の間に、音声の開始の失敗・時間切れ（0x3C）は無い（録音の停止のあとに 1 行）"))
    }

    @Test func aTimedOutReadKeepsWhatItFound() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "audio-summary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root)
        try FileManager.default.createDirectory(at: paths.logsDirectory, withIntermediateDirectories: true)
        try Self.log.write(to: paths.audioLogFile, atomically: true, encoding: .utf8)
        struct Runner: DiagnosticsCommandRunning {
            func run(_ argv: [String], output: URL, timeout: Duration) async -> DiagnosticsCommandResult {
                try? Data((AudioSummaryTests.sys("18:55:40.100", "E  coreaudiod[627:4b0] (CoreAudio) StartIOThread: got an error from starting the IO thread, Error: 0x3C") + "\n").utf8).write(to: output)
                return DiagnosticsCommandResult(exitCode: 15, timedOut: true)
            }
        }
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-14T10:00:00Z"))
        let text = await AudioSummary.run(paths: paths, runner: Runner(), now: now)
        #expect(text.contains("macOS のログ: 途中まで読めた（90 秒で時間切れ）"))
        #expect(text.contains("音声の開始の失敗 1 行"))
    }

    @Test func namesEchoCancellationAsOutsideTheMitigation() {
        let log = Self.log
            .replacingOccurrences(of: "mic engine: HAL IOProc (bluetooth input)", with: "mic engine: AVAudioEngine")
            .replacingOccurrences(of: "[App] meeting app launched", with: "[RecordingSession] sources: system audio; microphone voice processing: on\n2026-12-14T18:55:20.000+09:00 N [App] meeting app launched")
        let text = AudioSummary.render(logText: log, scan: AudioSummary.SystemScan())
        #expect(text.contains("AVAudioEngine（エコー除去あり"))
    }

    @Test func aRecordingStoppedFromPauseOrGraceEndsTheSpan() {
        for from in ["paused", "grace"] {
            let log = Self.log.replacingOccurrences(of: "[devices] recording -> idle on manualStop", with: "[devices] \(from) -> idle on timerFired")
            let scan = AudioSummary.SystemScan(lines: [
                Self.sys("18:57:00.000", "E  coreaudiod[627:4b0] (CoreAudio) StartIOThread: got an error from starting the IO thread, Error: 0x3C"),
            ])
            let text = AudioSummary.render(logText: log, scan: scan)
            #expect(text.contains("停止 18:56:00"))
            #expect(text.contains("（録音の停止のあとに 1 行）"))
            #expect(text.contains("18:56:00 0 本（録音の停止）"))
        }
    }

    @Test func failuresBeforeTheRecordingAreCountedApart() {
        let scan = AudioSummary.SystemScan(lines: [
            Self.sys("18:54:55.000", "E  coreaudiod[627:4b0] (CoreAudio) StartIOThread: got an error from starting the IO thread, Error: 0x3C"),
        ], since: ISO8601DateFormatter().date(from: "2026-12-14T09:55:00Z"))
        let text = AudioSummary.render(logText: Self.log, scan: scan)
        #expect(text.contains("（録音の開始の前に 1 行）"))
        #expect(text.contains("\(AudioSummary.clock(ISO8601DateFormatter().date(from: "2026-12-14T09:55:00Z")!)) 以降だけ読んだ"))
    }
}
