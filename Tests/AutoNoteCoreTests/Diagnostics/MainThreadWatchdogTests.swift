import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore

@Suite struct MainThreadWatchdogTests {
    /// A watchdog on a queue the test can hold, with a clock the test moves by hand. The timer is set an hour
    /// apart so only the test's own `tick()` calls check.
    private final class Bench: Sendable {
        let watched = DispatchQueue(label: "test.watched")
        let clock = Mutex<Double>(100)
        let stalls = Mutex<[Double]>([])
        let recoveries = Mutex<[Double]>([])
        let watchdog = Mutex<MainThreadWatchdog?>(nil)

        func make(thresholds: [Double] = [10, 60], repeatEvery: Double = 0) -> MainThreadWatchdog {
            let w = MainThreadWatchdog(target: watched, interval: 3600, thresholds: thresholds, repeatEvery: repeatEvery,
                                       now: { self.clock.withLock { $0 } },
                                       onStall: { waited in self.stalls.withLock { $0.append(waited) } },
                                       onRecover: { waited in self.recoveries.withLock { $0.append(waited) } })
            watchdog.withLock { $0 = w }
            w.start()
            return w
        }

        func advance(_ seconds: Double) { clock.withLock { $0 += seconds } }

        /// Lets the watched queue run what it holds, then waits until the watchdog has seen the answer.
        func drain(_ w: MainThreadWatchdog) async {
            watched.sync {}
            // The answer hops to the watchdog's own queue; one more check on it after the hop is enough.
            let deadline = ContinuousClock.now + testPatience
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
                if w.isIdle { return }
            }
        }
    }

    @Test func aQueueThatAnswersIsNeverReported() async {
        let bench = Bench()
        let w = bench.make()
        for _ in 0..<5 {
            w.tick()
            await bench.drain(w)
            bench.advance(30)
        }
        #expect(bench.stalls.withLock { $0 }.isEmpty)
        #expect(bench.recoveries.withLock { $0 }.isEmpty)
        w.stop()
    }

    @Test func aStuckQueueIsReportedOncePerThresholdAndOnceWhenItRunsAgain() async {
        let bench = Bench()
        let w = bench.make(thresholds: [10, 60])
        bench.watched.suspend()
        w.tick()                    // sends the block at t=100
        bench.advance(5); w.tick()  // 5 s: nothing yet
        #expect(bench.stalls.withLock { $0 }.isEmpty)
        bench.advance(6); w.tick()  // 11 s
        bench.advance(1); w.tick()  // 12 s: 10 s already reported
        bench.advance(50); w.tick() // 62 s
        bench.advance(100); w.tick() // 162 s: no threshold left
        #expect(bench.stalls.withLock { $0 } == [11, 62])
        bench.advance(3)
        bench.watched.resume()
        await bench.drain(w)
        #expect(bench.recoveries.withLock { $0 } == [165])
        w.stop()
    }

    @Test func aWaitThatJumpsPastSeveralThresholdsReportsEach() async {
        let bench = Bench()
        let w = bench.make(thresholds: [10, 60, 300])
        bench.watched.suspend()
        w.tick()
        bench.advance(400); w.tick()
        #expect(bench.stalls.withLock { $0 } == [400, 400, 400])
        bench.watched.resume()
        await bench.drain(w)
        w.stop()
    }

    @Test func aStallPastTheLastThresholdIsReportedAgainEveryRepeat() async {
        let bench = Bench()
        let w = bench.make(thresholds: [10], repeatEvery: 100)
        bench.watched.suspend()
        w.tick()
        bench.advance(11); w.tick()   // 11 s: the threshold
        bench.advance(50); w.tick()   // 61 s: nothing new
        bench.advance(50); w.tick()   // 111 s: 10 + 100
        bench.advance(250); w.tick()  // 361 s: 210 and 310
        #expect(bench.stalls.withLock { $0 } == [11, 111, 361, 361])
        bench.watched.resume()
        await bench.drain(w)
        #expect(bench.recoveries.withLock { $0 } == [361])
        w.stop()
    }

    @Test func onlyOneBlockIsOutstandingWhileTheQueueIsStuck() async {
        let bench = Bench()
        let w = bench.make()
        bench.watched.suspend()
        for _ in 0..<20 { w.tick(); bench.advance(1) }
        bench.watched.resume()
        await bench.drain(w)
        #expect(w.sentCount == 1)
        w.stop()
    }

    @Test func aShortWaitThatWasNotReportedDoesNotReportARecovery() async {
        let bench = Bench()
        let w = bench.make(thresholds: [10])
        bench.watched.suspend()
        w.tick()
        bench.advance(4); w.tick()
        bench.watched.resume()
        await bench.drain(w)
        #expect(bench.stalls.withLock { $0 }.isEmpty)
        #expect(bench.recoveries.withLock { $0 }.isEmpty)
        w.stop()
    }

    @Test func aBlockFromBeforeStopIsIgnored() async {
        let bench = Bench()
        let w = bench.make(thresholds: [10])
        bench.watched.suspend()
        w.tick()
        bench.advance(20); w.tick()
        w.stop()
        bench.watched.resume()
        bench.watched.sync {}
        try? await Task.sleep(for: .milliseconds(50))
        #expect(bench.stalls.withLock { $0 } == [20])
        #expect(bench.recoveries.withLock { $0 }.isEmpty)
    }
}
