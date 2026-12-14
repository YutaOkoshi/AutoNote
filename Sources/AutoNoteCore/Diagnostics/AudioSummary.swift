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
        "(process != \"AutoNoteApp\" AND eventMessage CONTAINS \"the server failed to start\")",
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
        let stop = entries.first { $0.category == "devices" && $0.message.hasPrefix("recording -> idle") }
        let meeting = first.message.split(separator: ":").first.map(String.init) ?? "?"
        out.append("録音 \(meeting): 開始 \(first.clock)、" + (stop.map { "停止 \($0.clock)" } ?? "録音中（停止の行なし）")
                   + "。固まったのがこの間でなければ、別の録音を読んでいる")
        let fields = first.message.components(separatedBy: "; ")
        if let machine = fields.first(where: { $0.hasPrefix("machine: ") }) { out.append("機器: " + clip(machine.dropFirst(9), 140)) }
        if let apps = fields.first(where: { $0.hasPrefix("meeting apps running: ") }) {
            out.append("録音の開始時に動いていた会議アプリ: " + clip(apps.dropFirst(22), 140))
        }

        // The microphone: route, which engine, and how many IOProcs AutoNote had on the input, over time.
        let route = entries.first { $0.category == "AudioRoute" && $0.message.contains("route at recording start ") }
        if let route, let r = route.message.range(of: "route at recording start ") {
            out.append("マイクの経路: " + route.message[r.upperBound...] + profileGuess(route.message))
        }
        let engine = engineKind(entries)
        out.append("マイクのエンジン: " + engine.description)
        out.append("AutoNote がマイクに開いた IOProc の本数: " + ioprocLine(entries, engine: engine, stop: stop))
        let starts = entries.filter { $0.category == "AudioTrace" && $0.message.hasPrefix("call AudioDeviceStart [") && !$0.message.contains("tap aggregate") }
        if !starts.isEmpty {
            out.append("マイクの開始 \(starts.count) 回: " + starts.prefix(3).map { "\($0.clock) \(clip(callTarget($0.message), 60))" }.joined(separator: ", ")
                       + (starts.count > 3 ? " …ほか \(starts.count - 3) 回" : ""))
        }
        let rebuilds = rebuildEntries(entries)
        let gaveUp = entries.first { $0.message.hasPrefix("mic gave up") }
        out.append("マイクの作り直し: \(rebuilds.count) 回" + (rebuilds.isEmpty ? "" : "（" + rebuilds.prefix(2).map { "\($0.clock) \(clip(reason(of: $0.message), 50))" }.joined(separator: ", ") + (rebuilds.count > 2 ? " …最後 \(rebuilds.last!.clock)" : "") + "）")
                   + (gaveUp.map { " / 諦めた \($0.clock)" } ?? ""))

        // Meeting apps and other processes that started an input: the meeting apps first, then the rest.
        let meetingLines = entries.filter { e in
            (e.category == "App" && (e.message.hasPrefix("meeting app launched") || e.message.hasPrefix("meeting app quit")))
            || (e.category == "AudioRoute" && isMeetingProcessLine(e.message))
        }
        let otherLines = entries.filter { $0.category == "AudioRoute" && !isMeetingProcessLine($0.message) && isOtherInputLine($0.message) }
        out.append("会議アプリの起動・終了・音声: \(meetingLines.count) 行")
        out += headAndTail(meetingLines, head: 2, tail: 5).map(line)
        out.append("ほかのアプリがマイクを始めた: \(otherLines.count) 行")
        out += headAndTail(otherLines, head: 1, tail: 2).map(line)

        let slow = entries.filter { $0.category == "AudioTrace" && ($0.message.hasPrefix("SLOW") || $0.message.hasPrefix("STUCK")) }
        out.append("遅い・戻らない呼び出し: \(slow.count) 件")
        out += headAndTail(slow, head: 1, tail: 2).map(line)

        out.append(contentsOf: systemLines(scan, timeline: holdTimeline(entries, stop: stop), engine: engine,
                                           rebuilds: rebuilds, start: first, stop: stop))
        return out.prefix(maxLines).joined(separator: "\n") + "\n"
    }

    // MARK: - Pieces

    static func line(_ e: Entry) -> String {
        "  \(e.clock) \(clip(e.message.replacing(#/^\d{8}-\d{4}-[0-9a-z]+: /#, with: "")))"
    }

    /// The first `head` and the last `tail` entries, with "…ほか N 行" between them when some were left out.
    static func headAndTail(_ entries: [Entry], head: Int, tail: Int) -> [Entry] {
        guard entries.count > head + tail else { return entries }
        var kept = Array(entries.prefix(head))
        kept.append(Entry(date: entries[head].date, clock: "  …", category: "", message: "ほか \(entries.count - head - tail) 行"))
        kept += entries.suffix(tail)
        return kept
    }

    /// `call AudioDeviceStart [microphone #111] -> status=0 in 0.6 ms` → `microphone #111 0.6 ms`.
    static func callTarget(_ message: String) -> String {
        guard let open = message.firstIndex(of: "["), let close = message.firstIndex(of: "]") else { return message }
        let took = message.range(of: " in ").map { String(message[$0.upperBound...]) } ?? ""
        let status = message.range(of: "status=").map { String(message[$0.upperBound...].prefix { $0 != " " }) } ?? ""
        return "\(message[message.index(after: open)..<close]) \(status == "0" ? "" : "status=\(status) ")\(took)"
    }

    /// One rebuild writes several `mic rebuild #N …` lines; only its first (`mic rebuild #N (reason) …`) counts.
    static func rebuildEntries(_ entries: [Entry]) -> [Entry] {
        entries.filter { $0.category == "MicrophoneSource" && $0.message.contains(#/^mic rebuild #\d+ \(/#) }
    }

    enum Engine: Equatable {
        case hal, avWithVoiceProcessing, av, unknown

        var description: String {
            switch self {
            case .hal: "HAL IOProc（Bluetooth・エコー除去なし。0.8.7 から保持を外して 1 本にする構成）"
            case .avWithVoiceProcessing: "AVAudioEngine（エコー除去あり。保持は外さない構成なので、0.8.7 の対処は働かない）"
            case .av: "AVAudioEngine（Bluetooth でない、またはエコー除去あり）"
            case .unknown: "不明（記録なし）"
            }
        }
    }

    static func engineKind(_ entries: [Entry]) -> Engine {
        let voiceProcessing = entries.contains { $0.message.contains("microphone voice processing: on") }
        guard let e = entries.last(where: { $0.category == "MicrophoneSource" && $0.message.hasPrefix("mic engine: ") }) else {
            return entries.contains { $0.message.hasPrefix("mic engine started") } ? (voiceProcessing ? .avWithVoiceProcessing : .av) : .unknown
        }
        if e.message.contains("HAL IOProc") { return .hal }
        return voiceProcessing ? .avWithVoiceProcessing : .av
    }

    /// How many IOProcs (or users of the input) AutoNote had on the microphone, as a short timeline.
    static func ioprocLine(_ entries: [Entry], engine: Engine, stop: Entry?) -> String {
        let timeline = holdTimeline(entries, stop: stop)
        guard !timeline.isEmpty else {
            return engine == .unknown ? "不明" : "1 本（取り込みだけ。Bluetooth の保持なし）"
        }
        let steps = timeline.map { "\($0.clock) \($0.count) 本" + ($0.note.isEmpty ? "" : "（\($0.note)）") }
        let shown = steps.count > 6 ? Array(steps.prefix(2)) + ["…ほか \(steps.count - 5) 回"] + Array(steps.suffix(3)) : steps
        return shown.joined(separator: " → ")
    }

    struct Step: Equatable {
        var date: Date
        var clock: String
        var count: Int
        var note: String
    }

    /// AutoNote's own users of the microphone: 2 while the Bluetooth hold is on (hold + capture), 1 once it is parked
    /// or released, 0 after the recording stopped. Consecutive equal counts are merged.
    static func holdTimeline(_ entries: [Entry], stop: Entry?) -> [Step] {
        var steps: [Step] = []
        func add(_ e: Entry, _ count: Int, _ note: String) {
            if let last = steps.last, last.count == count { return }
            steps.append(Step(date: e.date, clock: e.clock, count: count, note: note))
        }
        for e in entries where e.category == "MicrophoneSource" {
            if stop.map({ e.date > $0.date }) == true { break }
            let m = e.message
            if m.hasPrefix("mic input hold started") { add(e, 2, "保持と取り込み") }
            else if m.contains("input hold taken again") { add(e, 2, "作り直し") }
            else if m.hasPrefix("mic input hold parked") { add(e, 1, "保持を外した") }
            else if m.hasPrefix("mic input hold released") { add(e, 1, "") }
        }
        if let stop, !steps.isEmpty { add(stop, 0, "録音の停止") }
        return steps
    }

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

    /// `<meeting>: process opened audio: us.zoom.xos pid 4242 …` (also `changed` and `closed audio`), when it is about
    /// an input or a device (a change of output alone is left out).
    static func isMeetingProcessLine(_ message: String) -> Bool {
        for marker in ["process opened audio: ", "process changed: ", "process closed audio: "] {
            if let r = message.range(of: marker) {
                let id = message[r.upperBound...].prefix { $0 != " " }
                let now = message.components(separatedBy: " (was: ").first ?? message
                return MeetingAppWatch.isMeetingApp(String(id)) && (now.contains("input") || now.contains(" on #") || marker.contains("closed"))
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

    static func systemLines(_ scan: SystemScan?, timeline: [Step], engine: Engine, rebuilds: [Entry], start: Entry, stop: Entry?) -> [String] {
        let span = "録音（\(start.clock)〜\(stop?.clock ?? "録音中")）"
        guard let scan else { return ["macOS のログ: 読んでいない"] }
        let all = scan.lines.compactMap(SystemHit.init)
        let during = all.filter { hit in stop.map { hit.date <= $0.date.addingTimeInterval(3) } ?? true }
        let after = all.count - during.count
        var out: [String] = []
        if let failure = scan.failure {
            out.append("macOS のログ: " + (during.isEmpty ? "読めなかった" : "途中まで読めた") + "（\(clip(failure, 80))）")
            if during.isEmpty {
                out.append("判定: macOS のログが読めないので、固まった時刻を上の「IOProc の本数」の行と照らす")
                return out
            }
        }
        guard let firstHit = during.first, let lastHit = during.last else {
            out.append("macOS のログ: \(span)の間に、音声の開始の失敗・時間切れ（0x3C）は無い" + (after > 0 ? "（録音の停止のあとに \(after) 行）" : ""))
            out.append("判定: この\(span)の間に、音声の開始が macOS の中で止まった記録は無い")
            return out
        }
        let byProcess = Dictionary(grouping: during, by: \.process).map { "\($0.key) \($0.value.count) 行" }.sorted()
        let timeouts = during.filter { $0.message.contains("0x3C") }.count
        out.append("macOS のログ: \(span)の間に音声の開始の失敗 \(during.count) 行（うち 0x3C = 時間切れ \(timeouts) 行）\(firstHit.clock)〜\(lastHit.clock): "
                   + byProcess.joined(separator: ", ") + (after > 0 ? "（停止のあとに さらに \(after) 行）" : ""))
        out += during.prefix(2).map { "  \($0.clock) \($0.process): \($0.message)" }
        let count: String
        if let step = timeline.last(where: { $0.date <= firstHit.date }) {
            count = step.count == 2 ? "2 本（保持と取り込み）" : step.count == 1 ? "1 本（取り込みだけ）" : "0 本（録音の停止のあと）"
        } else if timeline.isEmpty {
            count = engine == .unknown ? "不明" : "1 本（取り込みだけ。Bluetooth の保持なし）"
        } else {
            count = "まだ開いていない（マイクの開始より前）"
        }
        let nearRebuild = rebuilds.last { $0.date <= firstHit.date && firstHit.date.timeIntervalSince($0.date) <= 10 }
        out.append("判定: \(span)の間に、音声の開始が macOS の中で失敗・時間切れになっている（\(byProcess.map { $0.split(separator: " ").first.map(String.init) ?? $0 }.joined(separator: ", "))）。"
                   + "最初の \(firstHit.clock) に AutoNote がマイクに開いていた IOProc: \(count)"
                   + (nearRebuild.map { "。その \(Int(firstHit.date.timeIntervalSince($0.date).rounded())) 秒前にマイクの作り直し（\(clip(reason(of: $0.message), 40))）" } ?? "")
                   + (engine == .avWithVoiceProcessing ? "。エコー除去ありの構成（対処の対象外）" : ""))
        return out
    }

    /// One `log show --style compact` line: `2026-12-14 18:49:31.791 Df coreaudiod[627:4b08b67] (CoreAudio) message`.
    /// Only the function and the error code are kept from the message (a device UID can carry a product name).
    struct SystemHit {
        var date: Date
        var clock: String
        var process: String
        var message: String

        init?(_ raw: String) {
            let parts = raw.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard parts.count == 5, let date = SystemHit.formatter.date(from: "\(parts[0]) \(parts[1].prefix(12))") else { return nil }
            self.date = date
            clock = String(parts[1].prefix(8))
            process = String(parts[3].prefix { $0 != "[" })
            let text = String(parts[4])
            let function = text.split(separator: " ").first { $0.contains("::") }.map(String.init) ?? ""
            let what = ["got an error from starting the IO thread", "the server failed to start"].first { text.contains($0) } ?? ""
            let code = text.firstMatch(of: #/Error: 0x[0-9A-Fa-f]+/#).map { String($0.output) } ?? ""
            message = [function.trimmingCharacters(in: CharacterSet(charactersIn: ":")), what, code].filter { !$0.isEmpty }.joined(separator: " ")
        }

        nonisolated(unsafe) static let formatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            return f
        }()
    }

    static func clip(_ s: some StringProtocol, _ n: Int = 150) -> String {
        let t = AudioStateSnapshot.maskAddresses(String(s))
        return t.count <= n ? t : String(t.prefix(n - 1)) + "…"
    }

    // MARK: - Running

    /// Reads `audio.log` (and the rotated `audio.log.1` before it) and macOS's log over the recording (from its start,
    /// at most six hours back, to its stop or now; 90 s at most), and renders the summary. `progress` gets a line
    /// before the slow part.
    public static func run(paths: AppPaths, runner: any DiagnosticsCommandRunning = ProcessCommandRunner(),
                           now: Date = Date(), progress: @Sendable (String) -> Void = { _ in }) async -> String {
        let older = (try? String(contentsOf: paths.audioLogFile.appendingPathExtension("1"), encoding: .utf8)) ?? ""
        let current = (try? String(contentsOf: paths.audioLogFile, encoding: .utf8)) ?? ""
        let text = older + current
        var scan: SystemScan?
        let (entries, found) = latestRecording(text)
        if found, let start = entries.first?.date {
            let stop = entries.first { $0.category == "devices" && $0.message.hasPrefix("recording -> idle") }?.date
            let since = max(start, now.addingTimeInterval(-6 * 3600)).addingTimeInterval(-5)
            progress("macOS のログを読んでいます（最大 90 秒）…")
            scan = await systemScan(since: since, until: stop.map { $0.addingTimeInterval(60) }, runner: runner)
        }
        return render(logText: text, scan: scan)
    }

    static func systemScan(since: Date, until: Date?, runner: any DiagnosticsCommandRunning) async -> SystemScan {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let out = FileManager.default.temporaryDirectory.appending(path: "autonote-audio-summary-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: out) }
        var argv = ["/usr/bin/log", "show", "--start", f.string(from: since)]
        if let until { argv += ["--end", f.string(from: until)] }
        argv += ["--style", "compact", "--predicate", predicate]
        let result = await runner.run(argv, output: out, timeout: .seconds(90))
        let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n").map(String.init).filter { SystemHit($0) != nil && !$0.contains(" log[") }
        if result.timedOut { return SystemScan(lines: lines, failure: "90 秒で時間切れ") }
        guard let code = result.exitCode else { return SystemScan(failure: "log show を起動できない") }
        guard code == 0 else {
            let last = text.split(separator: "\n").last { SystemHit(String($0)) == nil }.map(String.init) ?? ""
            return SystemScan(lines: lines, failure: "終了コード \(code)" + (last.isEmpty ? "" : ": " + last))
        }
        return SystemScan(lines: lines)
    }
}
