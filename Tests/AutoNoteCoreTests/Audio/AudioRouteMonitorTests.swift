import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

/// The looks at the audio state must never hold up a recording: each read goes to the audio server, and the case this
/// log exists for is a server that does not answer.
@Suite struct AudioRouteMonitorTests {
    private static let empty = AudioStateSnapshot(devices: [], processes: [], defaultInput: nil, defaultOutput: nil)

    private func waitUntil(_ timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func stopDoesNotWaitForAReadTheAudioServerDoesNotAnswer() async {
        let entered = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let monitor = CoreAudioRouteMonitor(pollInterval: 0.02, capture: {
            entered.withLock { $0 += 1 }
            release.wait()
            return Self.empty
        })
        monitor.start(label: "test")
        #expect(await waitUntil { entered.withLock { $0 } == 1 })
        let started = Date()
        monitor.stop()
        #expect(Date().timeIntervalSince(started) < 1)
        // While that read waits, no second one starts behind it.
        try? await Task.sleep(for: .milliseconds(150))
        #expect(entered.withLock { $0 } == 1)
        release.signal()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(entered.withLock { $0 } == 1)   // and none after the stop
    }
}
