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
        file.append("N [Test] first", at: Date(timeIntervalSince1970: 1_800_000_000))
        file.append("E [Test] second\nwith a break")
        file.flush()
        let lines = read(file.url).split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix(" N [Test] first") && lines[0].hasPrefix("2027-01-15T"))
        // Fractional seconds, so two calls a few milliseconds apart can be told apart.
        #expect(lines[0].contains("."))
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
        file.flush()
        let text = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
        #expect(text.contains(" N [ProcessTapSource] tap created\n"))
        #expect(text.contains(" E [ProcessTapSource] start timeout\n"))
        #expect(text.contains(" N [ProcessTapSource] device \"Desk Speakers\"\n"))
    }

    @Test func withoutAFileNothingIsWrittenAnywhereOnDisk() {
        AudioLog.install(nil)
        #expect(AudioLog.file == nil)
        AudioLog(category: "Test").notice("goes to the unified log only")
    }
}
