import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

@Suite struct DiagnosticsCollectorTests {
    /// Stands in for the commands: `ps` lists the processes it was given, `sample` writes its report unless told the
    /// process is off limits, `ditto` zips for real (so the test opens what the owner would send).
    private final class FakeRunner: DiagnosticsCommandRunning, Sendable {
        let ps: String
        let unsampleable: Set<String>
        let failing: Set<String>
        let zipWorks: Bool
        let cutShort: Set<String>
        let ran = Mutex<[[String]]>([])

        init(ps: String, unsampleable: Set<String> = [], failing: Set<String> = [], zipWorks: Bool = true, cutShort: Set<String> = []) {
            self.ps = ps; self.unsampleable = unsampleable; self.failing = failing; self.zipWorks = zipWorks; self.cutShort = cutShort
        }

        func run(_ argv: [String], output: URL, timeout: Duration) async -> DiagnosticsCommandResult {
            ran.withLock { $0.append(argv) }
            func put(_ text: String, _ url: URL = output) { try? Data(text.utf8).write(to: url) }
            switch argv[0] {
            case "/bin/ps" where argv[2] == "pid=,comm=":
                put(ps); return DiagnosticsCommandResult(exitCode: 0, seconds: 0.1)
            case "/usr/bin/sample":
                let pid = argv[1]
                if unsampleable.contains(pid) {
                    put("sample cannot examine process \(pid) because it is owned by another user\n")
                    return DiagnosticsCommandResult(exitCode: 1, seconds: 0.2)
                }
                if cutShort.contains(pid) {
                    put("Sampling process \(pid) for 5 seconds\n")
                    put("Call graph:\n", URL(filePath: argv[argv.count - 1]))
                    return DiagnosticsCommandResult(exitCode: 15, timedOut: true, seconds: 30)
                }
                put("Sampling process \(pid) for 5 seconds\n")
                put("Call graph:\n  main  (in zoom.us)  load address /Users/someone/Library/x.dylib\n", URL(filePath: argv[argv.count - 1]))
                return DiagnosticsCommandResult(exitCode: 0, seconds: 5.3)
            case "/usr/bin/ditto":
                guard zipWorks else { return DiagnosticsCommandResult(exitCode: 1) }
                return await ProcessCommandRunner().run(argv, output: output, timeout: timeout)
            default:
                if failing.contains(argv[0]) {
                    put("not permitted\n"); return DiagnosticsCommandResult(exitCode: 1, seconds: 0.3)
                }
                put("output of \(argv[0]) at /Users/someone/Desktop\n")
                return DiagnosticsCommandResult(exitCode: 0, seconds: 1)
            }
        }
    }

    private static let ps = """
        1 /sbin/launchd
      312 /usr/sbin/coreaudiod
     4100 /Applications/zoom.us.app/Contents/MacOS/zoom.us
     4107 /Applications/zoom.us.app/Contents/Frameworks/aomhost.app/Contents/MacOS/aomhost
     5200 /Applications/AutoNote.app/Contents/MacOS/AutoNoteApp
     6000 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome

    """

    private func collector(_ dir: URL, runner: FakeRunner, log: String? = "2026-12-08T10:00:00.000+09:00 N [AudioTrace] call AudioDeviceStart -> status=0 in 3.0 ms\n",
                           audioState: @escaping @Sendable () -> [String] = { ["default input: none"] },
                           pending: [AudioTrace.Pending] = [], at date: Date = Date(timeIntervalSince1970: 1_800_000_000), keep: Int = 5,
                           audioStateTimeout: Duration = .seconds(5), clients: [Int32] = [],
                           appStatus: @escaping @Sendable () async -> [String] = { ["recorder: recording"] },
                           appStatusTimeout: Duration = .seconds(5)) throws -> DiagnosticsCollector {
        var logs: [URL] = []
        if let log {
            let url = dir.appending(path: "audio.log")
            try Data(log.utf8).write(to: url)
            logs = [url]
        }
        let files = logs
        return DiagnosticsCollector(outputDirectory: dir.appending(path: "diagnostics"), logFiles: { files }, runner: runner,
                                    appStatus: appStatus, audioState: { DiagnosticsCollector.AudioState(lines: audioState(), clientPIDs: clients) },
                                    inFlight: { pending },
                                    machine: { ["machine: Mac16,1"] }, home: "/Users/someone", now: { date }, keep: keep, audioStateTimeout: audioStateTimeout,
                                    appStatusTimeout: appStatusTimeout)
    }

    /// Unzips what `collect` returned and gives the folder inside.
    private func open(_ zip: URL) async throws -> URL {
        #expect(zip.pathExtension == "zip")
        let out = try TemporaryDirectory.make()
        let r = await ProcessCommandRunner().run(["/usr/bin/ditto", "-x", "-k", zip.path, out.path], output: out.appending(path: "ditto.log"), timeout: .seconds(30))
        #expect(r.succeeded)
        return out.appending(path: zip.deletingPathExtension().lastPathComponent)
    }

    private func text(_ folder: URL, _ name: String) -> String { (try? String(contentsOf: folder.appending(path: name), encoding: .utf8)) ?? "" }

    @Test func theZipHoldsTheLogTheSamplesAndWhatWasCollected() async throws {
        let dir = try TemporaryDirectory.make()
        let runner = FakeRunner(ps: Self.ps)
        let zip = try await collector(dir, runner: runner).collect()
        #expect(zip.lastPathComponent.hasPrefix("AutoNote-diagnostics-") && zip.deletingLastPathComponent().lastPathComponent == "diagnostics")
        let folder = try await open(zip)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        #expect(names == ["README.txt", "summary.txt", "machine.txt", "autonote-status.txt", "autonote-calls-in-flight.txt", "audio-state.txt",
                          "autonote-audio.log", "processes.txt", "sample-zoom.us-4100.txt", "sample-coreaudiod-312.txt",
                          "sample-AutoNoteApp-5200.txt", "sample-aomhost-4107.txt", "system-audio-log.txt", "system-profiler-audio.txt",
                          "mdm-enrollment.txt", "system-extensions.txt", "top.txt", "process-start-times.txt"])
        #expect(text(folder, "autonote-audio.log").contains("call AudioDeviceStart"))
        #expect(text(folder, "autonote-status.txt") == "recorder: recording\n")
        #expect(text(folder, "autonote-calls-in-flight.txt").hasPrefix("no call into the audio system is waiting (of the calls AutoNote times"))
        let summary = text(folder, "summary.txt")
        #expect(summary.contains("sample-zoom.us-4100.txt: ok (5.3 s)"))
        #expect(summary.contains("system-audio-log.txt: ok (1.0 s)"))
        #expect(summary.contains("autonote-audio.log: ok"))
        // The folder the zip was made from is gone: one thing to send.
        #expect(try FileManager.default.contentsOfDirectory(atPath: zip.deletingLastPathComponent().path) == [zip.lastPathComponent])
    }

    @Test func theHomeFolderIsWrittenAsTildeInEveryFile() async throws {
        let dir = try TemporaryDirectory.make()
        let folder = try await open(try await collector(dir, runner: FakeRunner(ps: Self.ps)).collect())
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            #expect(!text(folder, name).contains("/Users/someone"), "\(name)")
        }
        #expect(text(folder, "sample-zoom.us-4100.txt").contains("load address ~/Library/x.dylib"))
    }

    @Test func otherProcessesAreListedWithoutTheirArguments() async throws {
        let dir = try TemporaryDirectory.make()
        let runner = FakeRunner(ps: Self.ps)
        _ = try await collector(dir, runner: runner).collect()
        let ps = try #require(runner.ran.withLock { $0.first { $0[0] == "/bin/ps" && $0[2] == "pid=,comm=" } })
        // `comm` is the executable; `args` / `command` would carry a meeting link.
        #expect(ps == ["/bin/ps", "-axo", "pid=,comm="])
        // The start times come from a second `ps`, again without arguments.
        #expect(runner.ran.withLock { $0.contains(["/usr/bin/env", "LC_ALL=C", "/bin/ps", "-axo", "pid=,lstart=,comm="]) })
        let samples = runner.ran.withLock { $0.filter { $0[0] == "/usr/bin/sample" } }
        #expect(Set(samples.map { $0[1] }) == ["4100", "312", "5200", "4107"])
        // Five seconds, a look every 10 ms (not the default 1 ms: AutoNote is recording while it is sampled).
        #expect(samples.allSatisfy { $0[2] == "5" && $0[3] == "10" && $0[4] == "-mayDie" && $0[5] == "-file" })
        let top = try #require(runner.ran.withLock { $0.first { $0[0] == "/usr/bin/top" } })
        #expect(Array(top[1...4]) == ["-l", "2", "-s", "1"])
    }

    @Test func whatCouldNotBeTakenIsSaidAndTheCommandsWordsAreKept() async throws {
        let dir = try TemporaryDirectory.make()
        let runner = FakeRunner(ps: Self.ps, unsampleable: ["312"], failing: ["/usr/bin/log"])
        let folder = try await open(try await collector(dir, runner: runner, log: nil, audioState: { Thread.sleep(forTimeInterval: 0.01); return ["x"] },
                                                        pending: [AudioTrace.Pending(name: "AudioDeviceStop", detail: "tap aggregate #91", seconds: 42.04)]).collect())
        let summary = text(folder, "summary.txt")
        #expect(summary.contains("sample-coreaudiod-312.txt: NOT TAKEN, FAILED (exit 1); see sample-coreaudiod-312.output.txt (the audio server belongs to the system; sampling it needs an administrator)"))
        #expect(text(folder, "sample-coreaudiod-312.output.txt").contains("owned by another user"))
        #expect(summary.contains("system-audio-log.txt: FAILED (exit 1) (a standard (non-administrator) user cannot read the system log)"))
        #expect(summary.contains("autonote-audio.log: MISSING"))
        #expect(summary.contains("AutoNote calls into the audio system waiting now: 1"))
        #expect(text(folder, "autonote-calls-in-flight.txt") == "AudioDeviceStop [tap aggregate #91] waiting for 42.0 s\n")
        #expect(summary.contains("sample-zoom.us-4100.txt: ok"))
    }

    @Test func anAudioSystemThatDoesNotAnswerDoesNotHoldUpTheRest() async throws {
        let dir = try TemporaryDirectory.make()
        // The read stays stuck until the bundle is made: that the bundle is made at all is the point.
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let zip = try await collector(dir, runner: FakeRunner(ps: Self.ps), audioState: { release.wait(); return ["late"] },
                                      audioStateTimeout: .milliseconds(100)).collect()
        let folder = try await open(zip)
        #expect(text(folder, "audio-state.txt") == "the audio system did not answer in time\n")
        #expect(text(folder, "summary.txt").contains("audio-state.txt: TIMED OUT (the audio server did not answer)"))
        #expect(text(folder, "summary.txt").contains("sample-zoom.us-4100.txt: ok"))
        #expect(text(folder, "summary.txt").contains("other apps running audio: unknown"))
    }

    @Test func aRecorderThatDoesNotAnswerDoesNotHoldUpTheRest() async throws {
        let dir = try TemporaryDirectory.make()
        let (stuck, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let zip = try await collector(dir, runner: FakeRunner(ps: Self.ps), appStatus: { for await _ in stuck {}; return ["late"] },
                                      appStatusTimeout: .milliseconds(100)).collect()
        let folder = try await open(zip)
        #expect(text(folder, "autonote-status.txt") == "AutoNote did not answer in time\n")
        #expect(text(folder, "summary.txt").contains("autonote-status.txt: TIMED OUT"))
        #expect(text(folder, "summary.txt").contains("sample-zoom.us-4100.txt: ok"))
    }

    @Test func aMeetingAppThatIsNotZoomIsSampledWhenItRunsAudio() async throws {
        let dir = try TemporaryDirectory.make()
        let ps = Self.ps + " 7000 /Applications/Microsoft Teams.app/Contents/MacOS/MSTeams\n  411 /usr/sbin/Core Audio Driver (ZoomAudioDevice.driver)\n"
        let runner = FakeRunner(ps: ps, unsampleable: ["411"])
        // 4100 is Zoom (sampled anyway), 7000 is Teams; Chrome (6000) has no audio open.
        let folder = try await open(try await collector(dir, runner: runner, clients: [4100, 7000]).collect())
        let sampled = Set(runner.ran.withLock { $0.filter { $0[0] == "/usr/bin/sample" }.map { $0[1] } })
        #expect(sampled == ["4100", "312", "5200", "4107", "7000", "411"])
        let summary = text(folder, "summary.txt")
        #expect(summary.contains("other apps running audio, sampled too: 1 "))
        #expect(summary.contains("sample-MSTeams-7000.txt: ok"))
        #expect(summary.contains("sample-Core_Audio_Driver__ZoomAudioDevice.driver_-411.txt: NOT TAKEN, FAILED (exit 1)"))
        #expect(summary.contains("sampling it needs an administrator"))
    }

    @Test func theLimitCutsHelpersBeforeTheAppsThatMatter() {
        let helpers = (0..<10).map { DiagnosticsCollector.RunningProcess(pid: 100 + Int32($0), path: "/Applications/zoom.us.app/Contents/Frameworks/h\($0)") }
        let all = helpers + DiagnosticsCollector.parseProcesses(Self.ps) + [DiagnosticsCollector.RunningProcess(pid: 7000, path: "/Applications/Teams.app/Contents/MacOS/MSTeams")]
        let picked = DiagnosticsCollector.sampleTargets(all, audioClients: [7000]).map(\.pid)
        #expect(Array(picked.prefix(4)) == [4100, 312, 5200, 7000])
        #expect(picked.count == 8)
    }

    @Test func aSampleThatWasCutShortIsNotCalledOk() async throws {
        let dir = try TemporaryDirectory.make()
        let folder = try await open(try await collector(dir, runner: FakeRunner(ps: Self.ps, cutShort: ["5200"])).collect())
        #expect(text(folder, "summary.txt").contains("sample-AutoNoteApp-5200.txt: PARTIAL, TIMED OUT after 30 s; see sample-AutoNoteApp-5200.output.txt"))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "sample-AutoNoteApp-5200.txt").path))
    }

    @Test func theClientsOfASnapshotLeaveOutApplesAndAutoNote() {
        let snap = AudioStateSnapshot(devices: [], processes: [
            .init(pid: 10, bundleID: "us.zoom.xos", runningInput: true, runningOutput: true),
            .init(pid: 11, bundleID: "com.apple.controlcenter", runningInput: true, runningOutput: false),
            .init(pid: 12, bundleID: "com.microsoft.teams2", runningInput: false, runningOutput: false),
            .init(pid: 13, bundleID: "com.yutaokoshi.autonote", runningInput: true, runningOutput: false),
        ], defaultInput: nil, defaultOutput: nil)
        #expect(DiagnosticsCollector.AudioState(snap, ownPID: 13).clientPIDs == [10])
    }

    @Test func twoRequestsInTheSameSecondGetAFolderEach() async throws {
        let dir = try TemporaryDirectory.make()
        let one = try collector(dir, runner: FakeRunner(ps: Self.ps)), two = try collector(dir, runner: FakeRunner(ps: Self.ps))
        async let a = one.collect(), b = two.collect()
        let (first, second) = try await (a, b)
        #expect(first != second)
        #expect(FileManager.default.fileExists(atPath: first.path) && FileManager.default.fileExists(atPath: second.path))
        #expect(text(try await open(first), "summary.txt").contains("sample-zoom.us-4100.txt: ok"))
    }

    @Test func bluetoothAddressesAreMaskedInEveryFile() {
        #expect(DiagnosticsCollector.sanitized("uid AC-90-85-12-AB-CD:input at /Users/someone/x", home: "/Users/someone") == "uid xx-xx-xx-xx-xx-xx:input at ~/x")
    }

    @Test func theSummaryGivesLocalTime() async throws {
        let dir = try TemporaryDirectory.make()
        let folder = try await open(try await collector(dir, runner: FakeRunner(ps: Self.ps)).collect())
        let first = text(folder, "summary.txt").split(separator: "\n").first.map(String.init) ?? ""
        #expect(first == "AutoNote diagnostics, collected \(DiagnosticsCollector.localTime(Date(timeIntervalSince1970: 1_800_000_000))) (local time, like every time in these files)")
    }

    @Test func withoutZoomTheSummarySaysSo() async throws {
        let dir = try TemporaryDirectory.make()
        let folder = try await open(try await collector(dir, runner: FakeRunner(ps: "  312 /usr/sbin/coreaudiod\n")).collect())
        #expect(text(folder, "summary.txt").contains("zoom.us is not running: no sample of it"))
    }

    @Test func aFailedZipLeavesTheFolderToSend() async throws {
        let dir = try TemporaryDirectory.make()
        let result = try await collector(dir, runner: FakeRunner(ps: Self.ps, zipWorks: false)).collect()
        // No half-made zip next to it to send by mistake.
        #expect(try FileManager.default.contentsOfDirectory(atPath: result.deletingLastPathComponent().path) == [result.lastPathComponent])
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: result.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(FileManager.default.fileExists(atPath: result.appending(path: "summary.txt").path))
    }

    @Test func onlyTheNewestBundlesAreKept() async throws {
        let dir = try TemporaryDirectory.make()
        var made: [String] = []
        for i in 0..<4 {
            let zip = try await collector(dir, runner: FakeRunner(ps: Self.ps), at: Date(timeIntervalSince1970: 1_800_000_000 + Double(i) * 60), keep: 2).collect()
            made.append(zip.lastPathComponent)
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "diagnostics").path).sorted()
        #expect(left == Array(made.suffix(2)))
    }

    @Test func zoomIsSampledFirstAndTheListIsCapped() {
        var processes = DiagnosticsCollector.parseProcesses(Self.ps)
        #expect(processes.count == 6 && processes.last?.name == "Google Chrome")
        #expect(DiagnosticsCollector.sampleTargets(processes).map(\.name) == ["zoom.us", "coreaudiod", "AutoNoteApp", "aomhost"])
        processes += (0..<20).map { DiagnosticsCollector.RunningProcess(pid: 7000 + $0, path: "/Applications/zoom.us.app/Contents/Frameworks/h\($0)") }
        let capped = DiagnosticsCollector.sampleTargets(processes)
        #expect(capped.count == 8 && capped.prefix(3).map(\.name) == ["zoom.us", "coreaudiod", "AutoNoteApp"])
    }

    @Test func theSystemLogIsLimitedToAudioAndLeavesOutWhatAMeetingAppSaysItself() {
        let p = DiagnosticsCollector.logPredicate
        #expect(p.contains("process == \"coreaudiod\""))
        // This app's recording path only: not the categories that deal with transcripts and minutes.
        #expect(p.contains("(subsystem == \"com.yutaokoshi.autonote\" AND process == \"AutoNoteApp\" AND category IN {\"App\", \"AudioTrace\""))
        #expect(!p.contains("Summar") && !p.contains("Transcri") && !p.contains("Minutes"))
        // Zoom's own lines only when they come from inside the audio frameworks.
        #expect(p.contains("(process == \"zoom.us\" AND (senderImagePath CONTAINS \"CoreAudio\""))
        #expect(!p.contains("process == \"zoom.us\" OR"))
    }

    @Test func theReadmeSaysWhatIsNotInside() {
        let readme = DiagnosticsCollector.readme.joined(separator: "\n")
        #expect(readme.contains("音声、文字起こし、議事録、会議の題名、参加者の名前"))
    }

    @Test func aRealCommandIsRunBoundedAndItsOutputKept() async throws {
        let dir = try TemporaryDirectory.make()
        let ok = await ProcessCommandRunner().run(["/bin/echo", "hello"], output: dir.appending(path: "a.txt"), timeout: .seconds(10))
        #expect(ok.succeeded)
        #expect(try String(contentsOf: dir.appending(path: "a.txt"), encoding: .utf8) == "hello\n")
        let slow = await ProcessCommandRunner().run(["/bin/sleep", "30"], output: dir.appending(path: "b.txt"), timeout: .milliseconds(200))
        #expect(slow.timedOut && !slow.succeeded && slow.seconds < 10)
        let missing = await ProcessCommandRunner().run(["/nonexistent/tool"], output: dir.appending(path: "c.txt"), timeout: .seconds(5))
        #expect(missing.exitCode == nil && !missing.succeeded)
    }
}

@Suite struct MachineReportTests {
    @Test func theSummaryNamesTheMachineTheSystemAndTheVersions() {
        let line = MachineReport.summary(zoom: "6.2.11 (43613)")
        #expect(line.hasPrefix("machine: ") && line.contains("macOS ") && line.contains("AutoNote \(AutoNoteVersion.current)"))
        #expect(line.hasSuffix("Zoom 6.2.11 (43613)"))
        #expect(MachineReport.summary(zoom: nil).hasSuffix("Zoom not found"))
        // Nothing that names the person.
        #expect(!line.contains(NSUserName()) || NSUserName().count < 3)
    }

    @Test func zoomsVersionIsReadFromItsInfoPlist() throws {
        let home = try TemporaryDirectory.make()
        #expect(MachineReport.bundleVersion(infoPlist: home.appending(path: "none.plist")) == nil)
        let contents = home.appending(path: "Applications/zoom.us.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": "6.2.11", "CFBundleVersion": "43613"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        #expect(MachineReport.bundleVersion(infoPlist: contents.appending(path: "Info.plist")) == "6.2.11 (43613)")
        // Zoom writes the build into the short version itself.
        let zoom: [String: Any] = ["CFBundleShortVersionString": "7.2.5 (90525)", "CFBundleVersion": "7.2.5.90525"]
        try PropertyListSerialization.data(fromPropertyList: zoom, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        #expect(MachineReport.bundleVersion(infoPlist: contents.appending(path: "Info.plist")) == "7.2.5 (90525)")
    }

    @Test func theDriverFoldersAreListed() {
        let lines = MachineReport.lines()
        #expect(lines.contains { $0.hasPrefix("/Library/Audio/Plug-Ins/HAL: ") })
        #expect(lines.contains { $0.hasPrefix("architecture: ") })
    }
}
