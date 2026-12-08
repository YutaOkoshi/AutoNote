import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore

@Suite struct AudioTraceTests {
    /// A trace whose clock and timers the test moves by hand.
    private final class Bench: Sendable {
        let lines = Mutex<[(error: Bool, text: String)]>([])
        let clock = Mutex<UInt64>(1_000_000_000)
        let timers = Mutex<[(after: Double, body: @Sendable () -> Void)]>([])

        func make(slow: Double = 0.25, marks: [Double] = [2, 10]) -> AudioTrace {
            AudioTrace(slowSeconds: slow, stuckMarks: marks,
                       write: { error, line in self.lines.withLock { $0.append((error, line)) } },
                       now: { self.clock.withLock { $0 } },
                       schedule: { after, body in self.timers.withLock { $0.append((after, body)) } })
        }

        func advance(_ seconds: Double) { clock.withLock { $0 += UInt64(seconds * 1e9) } }
        /// Runs the timers that wait now (what they schedule waits for the next tick).
        func tick() {
            let due = timers.withLock { t in defer { t = [] }; return t }
            for t in due { t.body() }
        }
        var texts: [String] { lines.withLock { $0.map(\.text) } }
    }

    @Test func aCallLeavesItsNameTargetTimeAndStatus() {
        let bench = Bench()
        let status: OSStatus = bench.make().call("AudioDeviceStart", "tap aggregate #91") { bench.advance(0.0123); return 0 }
        #expect(status == 0)
        #expect(bench.texts == ["call AudioDeviceStart [tap aggregate #91] -> status=0 in 12.3 ms"])
        #expect(bench.lines.withLock { $0[0].error } == false)
    }

    @Test func aFailedStatusIsAnErrorLineWithItsFourCharacters() {
        let bench = Bench()
        let nope = OSStatus(bitPattern: 0x6E6F7065)   // 'nope'
        _ = bench.make().call("AudioHardwareCreateProcessTap") { nope }
        #expect(bench.texts == ["call AudioHardwareCreateProcessTap -> status=1852797029 ('nope') in 0.0 ms"])
        #expect(bench.lines.withLock { $0[0].error })
        #expect(AudioTrace.fourCharacters(-50) == "no four-character code")
    }

    @Test func anAnswerThatIsNotAStatusIsNotAFailure() {
        let bench = Bench()
        // A permission state: 1 is "denied", an answer, not a failed call.
        let state: Int = bench.make().call("TCCAccessPreflight", "kTCCServiceAudioCapture") { 1 }
        #expect(state == 1)
        #expect(bench.texts == ["call TCCAccessPreflight [kTCCServiceAudioCapture] -> result=1 in 0.0 ms"])
        #expect(bench.lines.withLock { $0[0].error } == false)
    }

    @Test func aSlowCallIsMarked() {
        let bench = Bench()
        bench.make().call("AudioHardwareDestroyAggregateDevice") { bench.advance(1.5) }
        #expect(bench.texts == ["SLOW call AudioHardwareDestroyAggregateDevice -> ok in 1500.0 ms"])
        #expect(bench.lines.withLock { $0[0].error })
    }

    @Test func aQuietCallIsWrittenOnlyWhenSlowOrFailed() {
        let bench = Bench()
        let trace = bench.make()
        _ = trace.call("read audio state", quiet: true) { bench.advance(0.01); return true }
        #expect(bench.texts.isEmpty)
        _ = trace.call("read audio state", quiet: true) { bench.advance(0.4); return true }
        #expect(bench.texts == ["SLOW call read audio state -> true in 400.0 ms"])
    }

    @Test func aCallThatDoesNotReturnIsReportedWhileItWaits() {
        let bench = Bench()
        let trace = bench.make()
        trace.call("AudioDeviceStop", "microphone #55") {
            #expect(trace.inFlight().map(\.name) == ["AudioDeviceStop"])
            bench.advance(1); bench.tick()             // 1 s: no mark passed yet
            bench.advance(1); bench.tick()
            bench.advance(1); bench.tick()             // 3 s: the 2 s mark is written once only
            bench.advance(7); bench.tick()
            #expect(trace.inFlight().first?.seconds == 10)
        }
        #expect(bench.texts == [
            "STUCK call AudioDeviceStop [microphone #55] has not returned after 2.0 s",
            "STUCK call AudioDeviceStop [microphone #55] has not returned after 10.0 s",
            "SLOW call AudioDeviceStop [microphone #55] -> ok in 10000.0 ms",
        ])
        #expect(trace.inFlight().isEmpty)
    }

    @Test func aTimerThatFiresAfterTheCallReturnedSaysNothing() {
        let bench = Bench()
        bench.make().call("AudioDeviceStart") { bench.advance(0.01) }
        bench.advance(5); bench.tick()
        #expect(bench.texts == ["call AudioDeviceStart -> ok in 10.0 ms"])
        // And with no call under way, nothing is left scheduled.
        #expect(bench.timers.withLock { $0.isEmpty })
    }

    @Test func manyCallsShareOneTimer() {
        let bench = Bench()
        let trace = bench.make()
        for _ in 0..<50 { trace.call("AudioObjectGetPropertyData", quiet: true) {} }
        #expect(bench.timers.withLock { $0.count } == 1)
        bench.tick()
        #expect(bench.timers.withLock { $0.isEmpty })
        trace.call("AudioObjectGetPropertyData", quiet: true) {}
        #expect(bench.timers.withLock { $0.count } == 1)   // armed again by the next call
    }

    @Test func aThrownErrorIsWrittenAndPassedOn() {
        struct Boom: Error {}
        let bench = Bench()
        let trace = bench.make()
        #expect(throws: Boom.self) { try trace.call("AVAudioEngine.start", quiet: true) { throw Boom() } }
        #expect(bench.texts == ["call AVAudioEngine.start -> threw Boom() in 0.0 ms"])
        #expect(trace.inFlight().isEmpty)
    }

    @Test func callsUnderWayAreListedLongestFirst() {
        let bench = Bench()
        let trace = bench.make()
        trace.call("outer") {
            bench.advance(3)
            trace.call("inner", "x") {
                bench.advance(1)
                #expect(trace.inFlight() == [AudioTrace.Pending(name: "outer", detail: "", seconds: 4),
                                             AudioTrace.Pending(name: "inner", detail: "x", seconds: 1)])
            }
        }
    }
}
