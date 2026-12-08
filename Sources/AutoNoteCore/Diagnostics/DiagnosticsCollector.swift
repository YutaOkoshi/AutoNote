import Foundation
import Synchronization

public struct DiagnosticsCommandResult: Sendable, Equatable {
    /// nil when the command could not be started.
    public var exitCode: Int32?
    public var timedOut: Bool
    public var seconds: Double

    public init(exitCode: Int32?, timedOut: Bool = false, seconds: Double = 0) {
        self.exitCode = exitCode; self.timedOut = timedOut; self.seconds = seconds
    }

    public var succeeded: Bool { exitCode == 0 && !timedOut }
}

public protocol DiagnosticsCommandRunning: Sendable {
    /// Runs `argv` (an absolute path first) with its standard output and error written to `output`; ends it when it
    /// runs longer than `timeout`.
    func run(_ argv: [String], output: URL, timeout: Duration) async -> DiagnosticsCommandResult
}

/// `Process`, off the caller's thread.
public struct ProcessCommandRunner: DiagnosticsCommandRunning {
    public init() {}

    public func run(_ argv: [String], output: URL, timeout: Duration) async -> DiagnosticsCommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runBlocking(argv, output: output, timeout: timeout))
            }
        }
    }

    private static func runBlocking(_ argv: [String], output: URL, timeout: Duration) -> DiagnosticsCommandResult {
        let started = Date()
        FileManager.default.createFile(atPath: output.path, contents: nil)
        guard let first = argv.first, let handle = try? FileHandle(forWritingTo: output) else { return DiagnosticsCommandResult(exitCode: nil) }
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(filePath: first)
        process.arguments = Array(argv.dropFirst())
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            try? handle.write(contentsOf: Data("could not start: \(error.localizedDescription)\n".utf8))
            return DiagnosticsCommandResult(exitCode: nil, seconds: Date().timeIntervalSince(started))
        }
        let c = timeout.components
        var timedOut = false
        if done.wait(timeout: .now() + Double(c.seconds) + Double(c.attoseconds) / 1e18) == .timedOut {
            timedOut = true
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                done.wait()
            }
        }
        return DiagnosticsCommandResult(exitCode: process.terminationStatus, timedOut: timedOut, seconds: Date().timeIntervalSince(started))
    }
}

/// Gathers what tells why another app (a meeting app) hangs while AutoNote records, into one zip the owner of the
/// Mac hands over: AutoNote's audio log, where the other app's threads are waiting (`sample`), the audio devices and
/// the processes that have them open, the system's audio log, and what machine it is.
///
/// It runs while the other app is still hung and before AutoNote is quit, so nothing here stops or changes audio.
/// Nothing needs an administrator: what cannot be had without one (a `sample` of the audio server, the system log
/// for a standard user) is tried, and `summary.txt` says what did not work.
/// Never in the bundle: audio, transcripts, minutes, meeting titles. Command lines of other processes are left out
/// (a meeting app's can hold a meeting link); the home folder's path is written as `~`.
public struct DiagnosticsCollector: Sendable {
    public struct RunningProcess: Sendable, Equatable {
        public var pid: Int32
        public var path: String

        public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    }

    /// A read of the audio system: its lines, and the processes that run audio now and are neither Apple's nor
    /// AutoNote (the meeting app is one of them, whichever it is).
    public struct AudioState: Sendable, Equatable {
        public var lines: [String]
        public var clientPIDs: [Int32]

        public init(lines: [String], clientPIDs: [Int32] = []) { self.lines = lines; self.clientPIDs = clientPIDs }

        public init(_ snapshot: AudioStateSnapshot, ownPID: Int32 = ProcessInfo.processInfo.processIdentifier) {
            lines = snapshot.lines()
            clientPIDs = snapshot.processes.filter { $0.isRunning && !$0.bundleID.hasPrefix("com.apple.") && $0.pid != ownPID }.map(\.pid)
        }
    }

    public static let folderPrefix = "AutoNote-diagnostics-"

    private let outputDirectory: URL
    private let logFiles: @Sendable () -> [URL]
    private let runner: any DiagnosticsCommandRunning
    private let appStatus: @Sendable () async -> [String]
    private let audioState: @Sendable () -> AudioState
    private let inFlight: @Sendable () -> [AudioTrace.Pending]
    private let machine: @Sendable () -> [String]
    private let home: String
    private let now: @Sendable () -> Date
    private let sampleSeconds: Int
    private let keep: Int
    private let audioStateTimeout: Duration
    private let appStatusTimeout: Duration

    /// `outputDirectory`: where the zips go; the newest `keep` stay. `appStatus`: what AutoNote is doing now (no
    /// meeting content); it is given 5 s. `audioState`: a read of the audio system; it is given 5 s.
    public init(outputDirectory: URL,
                logFiles: @escaping @Sendable () -> [URL] = { AudioLog.file?.files() ?? [] },
                runner: any DiagnosticsCommandRunning = ProcessCommandRunner(),
                appStatus: @escaping @Sendable () async -> [String] = { [] },
                audioState: @escaping @Sendable () -> AudioState = { AudioState(AudioStateSnapshot.capture()) },
                inFlight: @escaping @Sendable () -> [AudioTrace.Pending] = { AudioTrace.shared.inFlight() },
                machine: @escaping @Sendable () -> [String] = { MachineReport.lines() },
                home: String = NSHomeDirectory(), now: @escaping @Sendable () -> Date = { Date() },
                sampleSeconds: Int = 5, keep: Int = 5, audioStateTimeout: Duration = .seconds(5),
                appStatusTimeout: Duration = .seconds(5)) {
        self.outputDirectory = outputDirectory; self.logFiles = logFiles; self.runner = runner; self.appStatus = appStatus
        self.audioState = audioState; self.inFlight = inFlight; self.machine = machine; self.home = home; self.now = now
        self.sampleSeconds = sampleSeconds; self.keep = max(1, keep); self.audioStateTimeout = audioStateTimeout
        self.appStatusTimeout = appStatusTimeout
    }

    // MARK: - What is gathered

    struct Step: Sendable, Equatable {
        var file: String
        var argv: [String]
        var timeout: Duration
        /// The command writes its report elsewhere (`sample -file`); what it prints is kept only when it failed.
        var report: String?
        var note: String = ""
    }

    /// The system log lines that bear on audio, and nothing a meeting app says about its meeting: the audio server,
    /// Apple's audio subsystems, this app's recording path, and only what Zoom logs from inside the audio frameworks.
    static let logPredicate = [
        "process == \"coreaudiod\"",
        "subsystem BEGINSWITH \"com.apple.coreaudio\"",
        "subsystem BEGINSWITH \"com.apple.audio\"",
        "(subsystem == \"\(AudioLog.subsystem)\" AND process == \"AutoNoteApp\" AND category IN {\(logCategories.map { "\"\($0)\"" }.joined(separator: ", "))})",
        "(process == \"zoom.us\" AND (senderImagePath CONTAINS \"CoreAudio\" OR senderImagePath CONTAINS \"AudioToolbox\" OR senderImagePath CONTAINS \"AVFAudio\"))",
        "(process == \"tccd\" AND eventMessage CONTAINS \"\(AudioLog.subsystem)\")",
    ].joined(separator: " OR ")

    /// This app's categories that go into the system log's extract: the recording path and what starts and stops it.
    /// The others (transcription, minutes, automations) stay out.
    static let logCategories = ["App", "AudioTrace", "AudioRoute", "AudioHealth", "ProcessTapSource", "MicrophoneSource",
                                "RecordingSession", "RecordingControl", "devices", "DeviceMonitor", "HotKeyCenter", "SocketServer"]

    /// Whose threads are sampled: Zoom and its helpers, the audio server and the audio drivers it hosts, AutoNote
    /// itself, and every other app that runs audio now (`audioClients`: a meeting app that is not Zoom). At most `limit`.
    static func sampleTargets(_ processes: [RunningProcess], audioClients: [Int32] = [], limit: Int = 8) -> [RunningProcess] {
        let clients = Set(audioClients)
        let wanted = processes.filter { p in
            p.path.contains("/zoom.us.app/") || p.name == "coreaudiod" || p.name == "AutoNoteApp" || isAudioDriverHost(p)
                || clients.contains(p.pid)
        }
        // Zoom's main process first: it is the one that must not be cut by the limit.
        return Array(wanted.sorted { (rank($0, clients), $0.pid) < (rank($1, clients), $1.pid) }.prefix(limit))
    }

    /// `Core Audio Driver (ZoomAudioDevice.driver)`: a virtual device's driver, run by the system's audio user.
    static func isAudioDriverHost(_ p: RunningProcess) -> Bool { p.name.hasPrefix("Core Audio Driver (") }

    static func needsAdministrator(_ p: RunningProcess) -> Bool { p.name == "coreaudiod" || isAudioDriverHost(p) }

    private static func rank(_ p: RunningProcess, _ clients: Set<Int32>) -> Int {
        switch p.name {
        case "zoom.us": 0
        case "coreaudiod": 1
        case "AutoNoteApp": 2
        default: clients.contains(p.pid) ? 3 : isAudioDriverHost(p) ? 5 : 4
        }
    }

    /// `sample` suspends the process each time it looks. Every 10 ms, not its default of 1 ms: one of the processes
    /// is AutoNote, recording, and another may be a meeting app in a call.
    static let sampleIntervalMilliseconds = 10

    /// `ps -axo pid=,comm=`: the pid, then the executable's path (which may hold spaces).
    static func parseProcesses(_ text: String) -> [RunningProcess] {
        text.split(separator: "\n").compactMap { line in
            let trimmed = line.drop(while: { $0 == " " })
            guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]) else { return nil }
            let path = trimmed[space...].trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : RunningProcess(pid: pid, path: path)
        }
    }

    func steps(processes: [RunningProcess], audioClients: [Int32] = [], folder: URL) -> [Step] {
        var steps = Self.sampleTargets(processes, audioClients: audioClients).map { p in
            let report = "sample-\(Self.fileSafe(p.name))-\(p.pid).txt"
            return Step(file: "sample-\(Self.fileSafe(p.name))-\(p.pid).output.txt",
                        argv: ["/usr/bin/sample", String(p.pid), String(sampleSeconds), String(Self.sampleIntervalMilliseconds), "-mayDie", "-file",
                               folder.appending(path: report).path],
                        timeout: .seconds(sampleSeconds + 25), report: report,
                        note: Self.needsAdministrator(p) ? "the audio server belongs to the system; sampling it needs an administrator" : "")
        }
        steps += [
            Step(file: "system-audio-log.txt",
                 argv: ["/usr/bin/log", "show", "--last", "15m", "--style", "compact", "--predicate", Self.logPredicate],
                 timeout: .seconds(90), note: "a standard (non-administrator) user cannot read the system log"),
            // When each process was started (no arguments here either): which of Zoom and AutoNote came first.
            Step(file: "process-start-times.txt", argv: ["/usr/bin/env", "LC_ALL=C", "/bin/ps", "-axo", "pid=,lstart=,comm="], timeout: .seconds(15)),
            Step(file: "system-profiler-audio.txt", argv: ["/usr/sbin/system_profiler", "SPAudioDataType"], timeout: .seconds(30)),
            Step(file: "mdm-enrollment.txt", argv: ["/usr/bin/profiles", "status", "-type", "enrollment"], timeout: .seconds(20)),
            Step(file: "system-extensions.txt", argv: ["/usr/bin/systemextensionsctl", "list"], timeout: .seconds(20)),
            // Two samples a second apart: `top` works the CPU share out from the difference, so the first table is
            // all zeros and the second is the one to read.
            Step(file: "top.txt", argv: ["/usr/bin/top", "-l", "2", "-s", "1", "-o", "cpu", "-n", "25", "-stats", "pid,command,cpu,mem,state,time"],
                 timeout: .seconds(30)),
        ]
        return steps
    }

    // MARK: - Collect

    /// Gathers everything and returns the zip. Takes about as long as the slowest step (the samples run side by side).
    public func collect() async throws -> URL {
        let fm = FileManager.default
        // The time to the second, and a few random characters: a request from the menu and one from the command line
        // in the same second get a folder each.
        let name = Self.folderPrefix + Self.stamp(now()) + "-" + String(UUID().uuidString.prefix(4)).lowercased()
        Self.log.notice("diagnostics requested (\(name))")
        let folder = outputDirectory.appending(path: name, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var summary = ["AutoNote diagnostics, collected \(Self.localTime(now())) (local time, like every time in these files)", ""]

        // What AutoNote knows, first: quick, and still there if a command below takes its whole time.
        write(machine(), to: folder.appending(path: "machine.txt"))
        // Given a time like every other step: this runs while something hangs, and it asks the recorder.
        let status = await Self.within(appStatusTimeout, appStatus)
        write(status ?? ["AutoNote did not answer in time"], to: folder.appending(path: "autonote-status.txt"))
        if status == nil { summary.append("autonote-status.txt: TIMED OUT (AutoNote's recorder did not answer)") }
        let pending = inFlight()
        write(pending.isEmpty ? ["no call into the audio system is waiting (of the calls AutoNote times; see the call lines in autonote-audio.log)"]
                              : pending.map { "\($0.name)\($0.detail.isEmpty ? "" : " [\($0.detail)]") waiting for \(String(format: "%.1f", $0.seconds)) s" },
              to: folder.appending(path: "autonote-calls-in-flight.txt"))
        summary.append("AutoNote calls into the audio system waiting now: \(pending.count)")

        let audioState = self.audioState
        let stateStarted = Date()
        let state = await DispatchQueue.global(qos: .userInitiated).runAwaiting(timeout: audioStateTimeout, { audioState() }, abandoned: { _ in })
        write(state?.lines ?? ["the audio system did not answer in time"], to: folder.appending(path: "audio-state.txt"))
        summary.append("audio-state.txt: " + (state == nil ? "TIMED OUT (the audio server did not answer)"
                                                           : "ok (\(String(format: "%.2f", Date().timeIntervalSince(stateStarted))) s)"))

        let logs = logFiles()   // oldest first
        for (index, file) in logs.enumerated() {
            let target = folder.appending(path: index == logs.count - 1 ? "autonote-audio.log" : "autonote-audio.older.log")
            try? fm.copyItem(at: file, to: target)
        }
        summary.append("autonote-audio.log: " + (fm.fileExists(atPath: folder.appending(path: "autonote-audio.log").path) ? "ok" : "MISSING (no log file yet)"))

        let processList = folder.appending(path: "processes.txt")
        let ps = await runner.run(["/bin/ps", "-axo", "pid=,comm="], output: processList, timeout: .seconds(15))
        summary.append("processes.txt: \(Self.describe(ps))")
        let processes = Self.parseProcesses((try? String(contentsOf: processList, encoding: .utf8)) ?? "")
        if !processes.contains(where: { $0.name == "zoom.us" }) { summary.append("zoom.us is not running: no sample of it") }
        let clients = (state?.clientPIDs ?? []).filter { pid in !processes.contains { $0.pid == pid && $0.path.contains("/zoom.us.app/") } }
        summary.append(state == nil ? "other apps running audio: unknown (the audio server did not answer), so only Zoom, the audio server and AutoNote are sampled"
                                    : "other apps running audio, sampled too: \(clients.count) (an app that hangs without audio open is not sampled, unless it is Zoom)")

        let steps = steps(processes: processes, audioClients: clients, folder: folder)
        let runner = self.runner
        let results = await withTaskGroup(of: (Int, DiagnosticsCommandResult).self) { group in
            for (index, step) in steps.enumerated() {
                group.addTask { (index, await runner.run(step.argv, output: folder.appending(path: step.file), timeout: step.timeout)) }
            }
            var out = [DiagnosticsCommandResult?](repeating: nil, count: steps.count)
            for await (index, result) in group { out[index] = result }
            return out
        }
        for (step, result) in zip(steps, results) {
            guard let result else { continue }
            let output = folder.appending(path: step.file)
            if let report = step.report {
                let made = fm.fileExists(atPath: folder.appending(path: report).path)
                let note = step.note.isEmpty ? "" : " (\(step.note))"
                if made && result.succeeded {
                    summary.append("\(report): ok (\(String(format: "%.1f", result.seconds)) s)")
                    try? fm.removeItem(at: output)
                } else if made {
                    // `sample` was ended, or ended badly, after it wrote something: the report may be cut short.
                    summary.append("\(report): PARTIAL, \(Self.describe(result)); see \(step.file)\(note)")
                } else {
                    summary.append("\(report): NOT TAKEN, \(Self.describe(result)); see \(step.file)\(note)")
                }
            } else {
                summary.append("\(step.file): \(Self.describe(result))\(result.succeeded || step.note.isEmpty ? "" : " (\(step.note))")")
            }
        }

        for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { sanitize(file) }
        write(summary, to: folder.appending(path: "summary.txt"))
        write(Self.readme, to: folder.appending(path: "README.txt"))

        let zip = outputDirectory.appending(path: name + ".zip")
        let zipped = await runner.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", folder.path, zip.path],
                                      output: outputDirectory.appending(path: name + ".zip.log"), timeout: .seconds(60))
        try? fm.removeItem(at: outputDirectory.appending(path: name + ".zip.log"))
        guard zipped.succeeded, fm.fileExists(atPath: zip.path) else {
            // The folder holds everything; it is what the owner sends then. A zip cut short would be sent by mistake.
            try? fm.removeItem(at: zip)
            prune()
            return folder
        }
        try? fm.removeItem(at: folder)
        prune()
        return zip
    }

    // MARK: - Pieces

    /// `body`'s value, or nil when it has not come back after `timeout` (it is left running: it cannot be stopped).
    static func within<T: Sendable>(_ timeout: Duration, _ body: @escaping @Sendable () async -> T) async -> T? {
        let resumed = Mutex(false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let finish: @Sendable (T?) -> Void = { value in
                let first = resumed.withLock { done -> Bool in defer { done = true }; return !done }
                if first { continuation.resume(returning: value) }
            }
            Task { finish(await body()) }
            Task { try? await Task.sleep(for: timeout); finish(nil) }
        }
    }

    private func write(_ lines: [String], to url: URL) {
        try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    /// In every text file: the home folder's path holds the account name, so it is written as `~`; a Bluetooth
    /// address is masked.
    private func sanitize(_ file: URL) {
        guard let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { return }
        let clean = Self.sanitized(text, home: home)
        if clean != text { try? Data(clean.utf8).write(to: file) }
    }

    static func sanitized(_ text: String, home: String) -> String {
        let masked = AudioStateSnapshot.maskAddresses(text)
        guard !home.isEmpty, home != "/" else { return masked }
        return masked.replacingOccurrences(of: home, with: "~")
    }

    private static let log = AudioLog(category: "App")

    static func localTime(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f.string(from: date)
    }

    /// Keeps the newest `keep` bundles (zips, and folders a failed zip left).
    private func prune() {
        let fm = FileManager.default
        let all = ((try? fm.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(Self.folderPrefix) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }   // the name holds the time
        for old in all.dropFirst(keep) { try? fm.removeItem(at: old) }
    }

    static func describe(_ r: DiagnosticsCommandResult) -> String {
        if r.timedOut { return "TIMED OUT after \(String(format: "%.0f", r.seconds)) s" }
        guard let code = r.exitCode else { return "COULD NOT START" }
        return code == 0 ? "ok (\(String(format: "%.1f", r.seconds)) s)" : "FAILED (exit \(code))"
    }

    static func fileSafe(_ name: String) -> String {
        String(name.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
    }

    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    static let readme = [
        "AutoNote の診断データです。AutoNote を動かしていると会議アプリ（Zoom など）に入れない・止まる原因を調べるために集めました。",
        "",
        "入っているもの",
        "- summary.txt: 何が取れて、何が取れなかったか",
        "- autonote-audio.log: AutoNote が音声の仕組みを呼んだ記録（時刻・呼び出し・かかった時間・結果）と、音声デバイスの変化",
        "- autonote-calls-in-flight.txt: 集めた時点で、戻ってきていない AutoNote の呼び出し",
        "- autonote-status.txt: 集めた時点の AutoNote の状態",
        "- audio-state.txt: 音声デバイスの一覧、既定の入出力、音声を開いているアプリ",
        "- autonote-audio.older.log: その前の記録（ログが 2 MB を超えて切り替わったあとにだけある）",
        "- sample-*.txt: Zoom・coreaudiod・AutoNote と、音声を使っているほかのアプリの各スレッドが、どこで待っていたか（5 秒ぶん、10 ミリ秒ごと）",
        "- sample-*.output.txt: sample が取れなかった・途中で切れたときに、sample コマンドが出した文言",
        "- top.txt: CPU とメモリを使っているプロセス。表が 2 つあり、CPU の値が正しいのは 2 つ目",
        "- system-audio-log.txt: macOS の音声まわりのログ（直近 15 分）",
        "- machine.txt、system-profiler-audio.txt、mdm-enrollment.txt、system-extensions.txt、processes.txt: 機種・macOS・入っている音声ドライバ・動いているプロセス",
        "- process-start-times.txt: 各プロセスが起動した時刻（会議アプリと AutoNote のどちらが先に動いていたか。形は Tue Dec  8 18:48:31 2026）",
        "",
        "時刻はどれも、この Mac の現地時刻です。autonote-audio.log の行の時刻は、呼び出しが戻った時刻（STUCK の行は、それを書いた時刻）です。",
        "",
        "入っていないもの",
        "- 音声、文字起こし、議事録、会議の題名、参加者の名前",
        "- ほかのアプリの起動時の引数（会議のリンクが入りうるため）",
        "",
        "入っているが、気にする人がいるかもしれないもの",
        "- 音声デバイスの名前（「◯◯の AirPods」のように持ち主の名前が付いていることがあります）",
        "- 動いているプログラムの場所（processes.txt、process-start-times.txt。アプリの名前と、ホームの下にあるものはフォルダ名も入ります。後者には、それぞれを起動した時刻も入ります）",
        "- 入れている管理・セキュリティソフトや VPN の名前（machine.txt、system-extensions.txt）",
        "- MDM に登録された Mac では、その登録先（mdm-enrollment.txt。勤務先や管理の業者が分かることがあります）",
        "",
        "書き換えてあるもの",
        "- ホームフォルダのパスは ~ に置き換えてあります（アカウント名が入るため）",
        "- Bluetooth のアドレスは xx-xx-xx-xx-xx-xx に置き換えてあります",
    ]
}
