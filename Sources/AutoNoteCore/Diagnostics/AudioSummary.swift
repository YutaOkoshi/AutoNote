import Foundation

/// `autonote audio-summary`: a short text (at most `maxLines` lines) about the latest recording's microphone and what
/// the audio system said meanwhile, to read off the screen or paste where the log files cannot be taken out (the
/// company Mac of the Zoom hang). Built from `audio.log` (and `audio.log.1`) and one `log show` of macOS's audio
/// errors since the recording started. No device names, no meeting content: transports, formats, bundle IDs, times.
public enum AudioSummary {
    public static let maxLines = 40

    /// What macOS's own log said about audio starts since the recording began. `lines`: `log show --style compact`
    /// output lines that match `predicate`; `failure`: why it could not be read (nil when it was read).
    public struct SystemScan: Sendable, Equatable {
        public var lines: [String]
        public var failure: String?

        public init(lines: [String] = [], failure: String? = nil) { self.lines = lines; self.failure = failure }
    }

    /// The other app's audio start that timed out (`0x3C`) or failed on the server side, and the client's own line.
    public static let predicate = [
        "(process == \"coreaudiod\" AND (eventMessage CONTAINS \"got an error from starting the IO thread\" OR eventMessage CONTAINS \"Error: 0x3C\"))",
        "eventMessage CONTAINS \"the server failed to start\"",
    ].joined(separator: " OR ")

    /// One line of `audio.log`: `2026-12-14T18:54:57.930+09:00 N [Category] message`.
    struct Entry: Equatable {
        var date: Date
        var clock: String          // HH:mm:ss, as written (the writer's time zone)
        var category: String
        var message: String
    }

    static func parse(_ line: Substring) -> Entry? {
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, parts[2].hasPrefix("["), parts[2].hasSuffix("]"),
              let date = isoFormatter.date(from: String(parts[0])) else { return nil }
        let stamp = parts[0]
        let clock = stamp.count >= 19 ? String(stamp.dropFirst(11).prefix(8)) : String(stamp)
        return Entry(date: date, clock: clock, category: String(parts[2].dropFirst().dropLast()), message: String(parts[3]))
    }

    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// The entries of the latest recording (from its `recording starting` line), or the last 400 when none is on file.
    static func latestRecording(_ logText: String) -> (entries: [Entry], found: Bool) {
        let entries = logText.split(separator: "\n").compactMap(parse)
        if let start = entries.lastIndex(where: { $0.category == "RecordingSession" && $0.message.contains("recording starting") }) {
            return (Array(entries[start...]), true)
        }
        return (Array(entries.suffix(400)), false)
    }

    /// When the latest recording started, for the system log query (nil when none is on file).
    public static func recordingStart(_ logText: String) -> Date? {
        let r = latestRecording(logText)
        return r.found ? r.entries.first?.date : nil
    }

    public static func render(logText: String, scan: SystemScan?) -> String {
        let (entries, found) = latestRecording(logText)
        var out: [String] = ["AutoNote の音声のまとめ（\(AutoNoteVersion.current)）"]
        guard found, let first = entries.first else {
            out.append("録音の記録がありません（audio.log に録音の開始の行が無い）。録音を始めてから、または起きた直後に実行してください。")
            return out.joined(separator: "\n") + "\n"
        }
        let meeting = first.message.split(separator: ":").first.map(String.init) ?? "?"
        out.append("録音 \(meeting) の開始 \(first.clock)")
        if let machine = first.message.range(of: "machine: ") {
            let rest = first.message[machine.upperBound...]
            out.append("機器: " + String(rest.prefix { $0 != ";" }))
        }

        func pick(_ match: (Entry) -> Bool, limit: Int) -> [Entry] { Array(entries.filter(match).prefix(limit)) }
        func line(_ e: Entry, _ text: String? = nil) -> String {
            let body = text ?? e.message.replacing(#/^\d{8}-\d{4}-[0-9a-z]+: /#, with: "")
            return "  \(e.clock) \(clip(body))"
        }

        // The microphone: route, engine, the IOProcs AutoNote opened on the input and when the hold was parked.
        out.append("マイク:")
        let mic = pick({ e in
            (e.category == "AudioRoute" && e.message.contains("route at recording start"))
            || (e.category == "MicrophoneSource" && (e.message.hasPrefix("mic engine") || e.message.contains("input hold")))
            || (e.category == "AudioTrace" && e.message.contains("AudioDeviceStart [") && !e.message.contains("tap aggregate"))
        }, limit: 9)
        out += mic.map { e in
            if e.category == "AudioRoute", let r = e.message.range(of: "route at recording start ") {
                return line(e, "経路 " + e.message[r.upperBound...] + " " + profileGuess(e.message))
            }
            return line(e)
        }
        let rebuilds = entries.filter { $0.category == "MicrophoneSource" && $0.message.hasPrefix("mic rebuild #") && $0.message.contains("(") && !$0.message.contains("): ") }
        let gaveUp = entries.first { $0.message.hasPrefix("mic gave up") }
        out.append("マイクの作り直し: \(rebuilds.count) 回" + (rebuilds.first.map { "（最初 \($0.clock) \(clip(reason(of: $0.message), 60))）" } ?? "")
                   + (gaveUp.map { " / 諦めた \($0.clock)" } ?? ""))

        // Meeting apps: launched, quit, and when their process opened or ran audio.
        let apps = pick({ e in
            (e.category == "App" && (e.message.hasPrefix("meeting app launched") || e.message.hasPrefix("meeting app quit")))
            || (e.category == "AudioRoute" && (isMeetingProcessLine(e.message) || isOtherInputLine(e.message)))
        }, limit: 8)
        out.append("会議アプリ・ほかのアプリのマイク: " + (apps.isEmpty ? "録音中の起動・音声の開始の記録なし" : ""))
        out += apps.map { line($0) }

        // Calls into the audio system that were slow or did not come back.
        let slow = entries.filter { $0.category == "AudioTrace" && ($0.message.hasPrefix("SLOW") || $0.message.hasPrefix("STUCK")) }
        out.append("遅い・戻らない呼び出し: \(slow.count) 件")
        out += slow.prefix(4).map { line($0) }

        // macOS's log: the other app's start that timed out.
        let stop = entries.first { $0.category == "devices" && $0.message.hasPrefix("recording -> idle") }
        if let stop { out.append("録音の停止: \(stop.clock)") }
        out.append(contentsOf: systemLines(scan, holdTimeline: holdTimeline(entries)))
        return out.prefix(maxLines).joined(separator: "\n") + "\n"
    }

    // MARK: - Pieces

    /// Bluetooth's HFP (the profile with a microphone) runs at 8–24 kHz mono; A2DP has no input.
    static func profileGuess(_ route: String) -> String {
        guard route.contains("in=bluetooth/") else { return "" }
        let rate = route.split(separator: "in=bluetooth/").last?.prefix { $0.isNumber }
        if let rate, let hz = Int(rate), hz <= 24_000 { return "（Bluetooth は通話用 HFP と見られる）" }
        return "（Bluetooth）"
    }

    static func reason(of message: String) -> String {
        guard let open = message.firstIndex(of: "("), let close = message[open...].firstIndex(of: ")") else { return message }
        return String(message[message.index(after: open)..<close])
    }

    /// `<meeting>: process opened audio: us.zoom.xos pid 4242 …` (also `changed` and `closed audio`).
    static func isMeetingProcessLine(_ message: String) -> Bool {
        for marker in ["process opened audio: ", "process changed: ", "process closed audio: "] {
            if let r = message.range(of: marker) {
                let id = message[r.upperBound...].prefix { $0 != " " }
                return MeetingAppWatch.isMeetingApp(String(id))
            }
        }
        return false
    }

    /// Another process (not AutoNote) opened or started an input: `… process opened audio: x pid 1 running input …`.
    static func isOtherInputLine(_ message: String) -> Bool {
        guard message.contains("process opened audio: ") || message.contains("process changed: ") else { return false }
        let now = message.components(separatedBy: " (was: ").first ?? message
        return now.contains("running input") && !now.contains(AppIdentity.bundleID + " ")
    }

    /// When AutoNote held the Bluetooth input with a second IOProc: (time, held) at each change, in order.
    static func holdTimeline(_ entries: [Entry]) -> [(Date, Bool)] {
        entries.compactMap { e in
            guard e.category == "MicrophoneSource" else { return nil }
            if e.message.hasPrefix("mic input hold started") || e.message.contains("input hold taken again") { return (e.date, true) }
            if e.message.hasPrefix("mic input hold parked") || e.message.hasPrefix("mic input hold released") { return (e.date, false) }
            return nil
        }
    }

    static func systemLines(_ scan: SystemScan?, holdTimeline: [(Date, Bool)]) -> [String] {
        guard let scan else { return ["macOS のログ: 読んでいない"] }
        if let failure = scan.failure { return ["macOS のログ: 読めなかった（\(clip(failure, 80))）"] }
        let hits = scan.lines.compactMap(SystemHit.init)
        guard let firstHit = hits.first, let lastHit = hits.last else {
            return ["macOS のログ: 録音の開始から、ほかのアプリの音声の開始の失敗・時間切れ（0x3C）は無い",
                    "判定: この録音の間に、音声の開始が macOS の中で止まった記録は無い"]
        }
        let byProcess = Dictionary(grouping: hits, by: \.process).map { "\($0.key) \($0.value.count) 行" }.sorted()
        let timeouts = hits.filter { $0.message.contains("0x3C") }.count
        var out = ["macOS のログ: 音声の開始の失敗 \(hits.count) 行（うち 0x3C = 時間切れ \(timeouts) 行）\(firstHit.clock)〜\(lastHit.clock): " + byProcess.joined(separator: ", ")]
        out += hits.prefix(3).map { "  \($0.clock) \($0.process): \(clip($0.message, 110))" }
        let held = holdTimeline.last { $0.0 <= firstHit.date }?.1
        let ioprocs = held.map { $0 ? "2 本（保持と取り込み）" : "1 本（取り込みだけ）" } ?? "不明（録音の前か、Bluetooth でない）"
        out.append("判定: 録音中に、ほかのアプリの音声の開始が macOS の中で失敗・時間切れになっている。最初の \(firstHit.clock) に AutoNote がマイクに開いていた IOProc: \(ioprocs)")
        return out
    }

    /// One `log show --style compact` line: `2026-12-14 18:49:31.791 Df coreaudiod[627:4b08b67] (CoreAudio) message`.
    struct SystemHit {
        var date: Date
        var clock: String
        var process: String
        var message: String

        init?(_ raw: String) {
            let parts = raw.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard parts.count == 5, let date = SystemHit.formatter.date(from: "\(parts[0]) \(parts[1].prefix(8))") else { return nil }
            self.date = date
            clock = String(parts[1].prefix(8))
            process = String(parts[3].prefix { $0 != "[" })
            message = AudioStateSnapshot.maskAddresses(String(parts[4]))
        }

        nonisolated(unsafe) static let formatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return f
        }()
    }

    static func clip(_ s: some StringProtocol, _ n: Int = 150) -> String {
        let t = AudioStateSnapshot.maskAddresses(String(s))
        return t.count <= n ? t : String(t.prefix(n - 1)) + "…"
    }

    // MARK: - Running

    /// Reads `audio.log` (and the rotated `audio.log.1` before it) and macOS's log since the recording started (at most
    /// six hours back, 60 s at most), and renders the summary.
    public static func run(paths: AppPaths, runner: any DiagnosticsCommandRunning = ProcessCommandRunner(),
                           now: Date = Date()) async -> String {
        let older = (try? String(contentsOf: paths.audioLogFile.appendingPathExtension("1"), encoding: .utf8)) ?? ""
        let current = (try? String(contentsOf: paths.audioLogFile, encoding: .utf8)) ?? ""
        let text = older + current
        var scan: SystemScan?
        if let start = recordingStart(text) {
            let since = max(start, now.addingTimeInterval(-6 * 3600)).addingTimeInterval(-5)
            scan = await systemScan(since: since, runner: runner)
        }
        return render(logText: text, scan: scan)
    }

    static func systemScan(since: Date, runner: any DiagnosticsCommandRunning) async -> SystemScan {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let out = FileManager.default.temporaryDirectory.appending(path: "autonote-audio-summary-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: out) }
        let result = await runner.run(["/usr/bin/log", "show", "--start", f.string(from: since), "--style", "compact", "--predicate", predicate],
                                      output: out, timeout: .seconds(60))
        let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
        guard result.exitCode == 0 else {
            let why = result.exitCode == nil ? "log show が動かない・時間切れ" : text.split(separator: "\n").last.map(String.init) ?? "終了コード \(result.exitCode!)"
            return SystemScan(failure: why)
        }
        let lines = text.split(separator: "\n").map(String.init).filter { SystemHit($0) != nil && !$0.contains(" log[") }
        return SystemScan(lines: lines)
    }
}
