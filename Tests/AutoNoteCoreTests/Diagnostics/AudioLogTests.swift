import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

@Suite struct AudioLogTests {
    private func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    @Test func linesAreStampedAndKeptInOrder() throws {
        let dir = try TemporaryDirectory.make()
        let file = DiagnosticsLogFile(url: dir.appending(path: "logs/audio.log"))
        let date = Date(timeIntervalSince1970: 1_800_000_000.123)
        file.append("N [Test] first", at: date)
        file.append("E [Test] second\nwith a break")
        file.flush()
        let lines = read(file.url).split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        // Local time with its offset and milliseconds, so two calls a few milliseconds apart can be told apart.
        let expected = ISO8601DateFormatter()
        expected.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        expected.timeZone = .current
        #expect(lines[0] == expected.string(from: date) + " N [Test] first")
        #expect(lines[0].contains(".123"))
        #expect(lines[1].hasSuffix("E [Test] second ⏎ with a break"))
    }

    @Test func theTwoFilesNeverHoldMoreThanTwiceTheLimit() throws {
        let dir = try TemporaryDirectory.make()
        let file = DiagnosticsLogFile(url: dir.appending(path: "audio.log"), maxBytes: 2048)
        for i in 0..<400 { file.append("N [Test] line \(i) " + String(repeating: "x", count: 40)) }
        let files = file.files()
        #expect(files.map(\.lastPathComponent) == ["audio.log.1", "audio.log"])
        for url in files {
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            #expect(size > 0 && size <= 2048)
        }
        // The newest line is in the current file; the oldest is gone.
        #expect(read(file.url).contains("line 399 "))
        #expect(!(read(file.url) + read(file.rotatedURL)).contains("line 0 "))
    }

    @Test func aFileLeftByAnEarlierRunIsAppendedTo() throws {
        let dir = try TemporaryDirectory.make()
        let url = dir.appending(path: "audio.log")
        let first = DiagnosticsLogFile(url: url)
        first.append("N [Test] before the restart"); first.flush()
        let second = DiagnosticsLogFile(url: url)
        second.append("N [Test] after the restart"); second.flush()
        #expect(read(url).contains("before the restart") && read(url).contains("after the restart"))
    }

    @Test func aFullFileThatCannotBeMovedAsideIsEmptiedAndTheLogGoesOn() throws {
        let dir = try TemporaryDirectory.make()
        let url = dir.appending(path: "audio.log")
        try Data(repeating: 0x78, count: 4096).write(to: url)
        // Something that is not a file sits where the old log would go, and it is not empty: neither removed nor replaced.
        let blocker = url.appendingPathExtension("1")
        try FileManager.default.createDirectory(at: blocker.appending(path: "kept"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: blocker.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blocker.path) }
        let file = DiagnosticsLogFile(url: url, maxBytes: 2048)
        file.append("N [Test] still writing"); file.flush()
        let text = read(url)
        #expect(text.hasSuffix("N [Test] still writing\n") && text.utf8.count < 2048)
    }

    @Test func aMessageReadsLikeTheUnifiedLogAndHidesWhatIsPrivate() {
        let status: Int32 = -50
        let message: AudioLogMessage = "start failed (\(status, privacy: .public)) on \("Someone's AirPods", privacy: .private) \(3.5)"
        #expect(message.text == "start failed (-50) on <private> 3.5")
    }
}

/// `AudioLog.install` is process-wide, so the tests that install a file run one after another.
@Suite(.serialized) struct AudioLogInstallTests {
    @Test func everyLevelReachesTheInstalledFileWithItsCategory() throws {
        let dir = try TemporaryDirectory.make()
        let file = DiagnosticsLogFile(url: dir.appending(path: "audio.log"))
        AudioLog.install(file)
        defer { AudioLog.install(nil) }
        let log = AudioLog(category: "ProcessTapSource")
        log.notice("tap created")
        log.error("start timeout")
        log.fileOnly("device \"Desk Speakers\"")
        log.notice("input device added: AC-90-85-12-AB-CD:input")
        file.flush()
        let text = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
        #expect(text.contains(" N [ProcessTapSource] tap created\n"))
        #expect(text.contains(" E [ProcessTapSource] start timeout\n"))
        #expect(text.contains(" N [ProcessTapSource] device \"Desk Speakers\"\n"))
        // No line keeps a Bluetooth address, whoever wrote it.
        #expect(text.contains("input device added: xx-xx-xx-xx-xx-xx:input") && !text.contains("AC-90"))
    }

    @Test func withoutAFileNothingIsWrittenAnywhereOnDisk() {
        AudioLog.install(nil)
        #expect(AudioLog.file == nil)
        AudioLog(category: "Test").notice("goes to the unified log only")
    }

    // Here because it installs a file too.
    @Test func theStateIsWrittenAtTheStartAndThenOnlyWhatChanged() async throws {
        let dir = try TemporaryDirectory.make()
        let file = DiagnosticsLogFile(url: dir.appending(path: "audio.log"))
        AudioLog.install(file)
        defer { AudioLog.install(nil) }
        let zoom = AudioStateSnapshot.Process(pid: 900, bundleID: "us.zoom.xos", runningInput: true, runningOutput: true)
        let looks = Mutex(0)
        let monitor = CoreAudioRouteMonitor(pollInterval: 0.02, capture: {
            let n = looks.withLock { n -> Int in n += 1; return n }
            return n < 3 ? AudioStateSnapshot(devices: [], processes: [], defaultInput: nil, defaultOutput: nil) : AudioStateSnapshot(devices: [], processes: [zoom], defaultInput: nil, defaultOutput: nil)
        })
        monitor.start(label: "m1")
        let deadline = Date().addingTimeInterval(5)
        while looks.withLock({ $0 }) < 5, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        monitor.stop()
        file.flush()
        let text = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
        #expect(text.components(separatedBy: "m1: audio state at recording start").count == 2)
        #expect(text.components(separatedBy: "m1: process opened audio: us.zoom.xos pid 900 running input+output").count == 2)
        // The first look's time is in the log whatever it was.
        #expect(text.contains("[AudioTrace] call read audio state [at recording start] -> ok in "))
    }
}
