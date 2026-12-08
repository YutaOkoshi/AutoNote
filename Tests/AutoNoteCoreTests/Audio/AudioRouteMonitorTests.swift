import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

/// The looks at the audio state must never hold up a recording: each read goes to the audio server, and the case this
/// log exists for is a server that does not answer.
@Suite struct AudioRouteMonitorTests {
    private static let empty = AudioStateSnapshot(devices: [], processes: [], defaultInput: nil, defaultOutput: nil)

    private func waitUntil(_ timeout: Double = 120, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func stopDoesNotWaitForAReadTheAudioServerDoesNotAnswer() async {
        let entered = Mutex(0), atOnce = Mutex((now: 0, most: 0))
        let release = DispatchSemaphore(value: 0)
        let monitor = CoreAudioRouteMonitor(pollInterval: 0.01, capture: {
            entered.withLock { $0 += 1 }
            atOnce.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
            release.wait()
            atOnce.withLock { $0.now -= 1 }
            return Self.empty
        })
        monitor.start(label: "test")
        #expect(await waitUntil { entered.withLock { $0 } == 1 })
        // The read is still stuck here, and `stop` comes back all the same.
        monitor.stop()
        #expect(entered.withLock { $0 } == 1)
        release.signal()
        // The stuck read has returned once a new recording's first look is in; none started in between.
        monitor.start(label: "again")
        #expect(await waitUntil { entered.withLock { $0 } == 2 })
        monitor.stop()
        release.signal()
        #expect(await waitUntil { atOnce.withLock { $0.now } == 0 })
        #expect(atOnce.withLock { $0.most } == 1)   // never two looks at once
        #expect(entered.withLock { $0 } == 2)
        for _ in 0..<4 { release.signal() }
    }

    @Test func aReadThatComesBackAfterTheStopWritesNothing() async throws {
        let dir = try TemporaryDirectory.make()
        let file = DiagnosticsLogFile(url: dir.appending(path: "audio.log"))
        let entered = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let monitor = CoreAudioRouteMonitor(pollInterval: 0.01, capture: {
            entered.withLock { $0 += 1 }
            release.wait()
            return Self.empty
        }, log: { line in file.append(line) })
        monitor.start(label: "late-read")
        #expect(await waitUntil { entered.withLock { $0 } == 1 })
        monitor.stop()
        release.signal()
        // A second recording's look goes through the same queue, so the late one has been dealt with by then.
        monitor.start(label: "second")
        #expect(await waitUntil { entered.withLock { $0 } == 2 })
        release.signal()
        #expect(await waitUntil { file.flush(); return ((try? String(contentsOf: dir.appending(path: "audio.log"), encoding: .utf8)) ?? "").contains("second: audio state at recording start") })
        monitor.stop()
        for _ in 0..<4 { release.signal() }   // lets a look that started meanwhile go
        file.flush()
        let text = try String(contentsOf: dir.appending(path: "audio.log"), encoding: .utf8)
        #expect(!text.contains("late-read"))
    }
}
