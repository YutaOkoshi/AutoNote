import Foundation
import Synchronization

/// Notices when a queue (the main queue in the app) stops running work: every `interval` it sends an empty block
/// to the queue and, while that block has not run, reports each threshold in `thresholds` the wait passes (and,
/// past the last one, every `repeatEvery` seconds, so a stall that never ends still shows how long it lasted), then
/// once more when the queue runs it again.
///
/// It runs on its own serial queue, so it keeps reporting while the watched queue is stuck. The callbacks come on
/// that queue; they must not wait for the watched queue. Only one block is outstanding at a time, so a stuck queue
/// does not fill up with them.
public final class MainThreadWatchdog: Sendable {
    public static let defaultThresholds: [Double] = [10, 60, 300]
    public static let defaultRepeat: Double = 3600

    private struct State {
        var timer: (any DispatchSourceTimer)?
        /// When the outstanding block was sent; nil while none is outstanding.
        var sentAt: Double?
        /// The thresholds already reported for the outstanding block.
        var reported = 0
        /// Bumped by each send, so a late block from before `stop` is ignored.
        var generation = 0
        /// How many blocks were sent (for tests).
        var sent = 0
    }

    private let target: DispatchQueue
    private let interval: Double
    private let thresholds: [Double]
    private let repeatEvery: Double
    private let now: @Sendable () -> Double
    private let onStall: @Sendable (_ waited: Double) -> Void
    private let onRecover: @Sendable (_ waited: Double) -> Void
    private let queue = DispatchQueue(label: "com.yutaokoshi.autonote.main-thread-watchdog", qos: .utility)
    private let state = Mutex(State())

    /// - Parameters:
    ///   - target: the queue to watch.
    ///   - interval: seconds between checks (and between the empty blocks while the queue runs).
    ///   - thresholds: waits, in seconds, that are each reported once per stall, in increasing order.
    ///   - repeatEvery: past the last threshold, the wait is reported again every this many seconds (0: never).
    ///   - onStall: called on the watchdog's queue with the wait so far, once per threshold passed.
    ///   - onRecover: called on the watchdog's queue with the whole wait, when a stall that was reported ends.
    public init(target: DispatchQueue = .main, interval: Double = 1, thresholds: [Double] = MainThreadWatchdog.defaultThresholds,
                repeatEvery: Double = MainThreadWatchdog.defaultRepeat,
                now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
                onStall: @escaping @Sendable (_ waited: Double) -> Void,
                onRecover: @escaping @Sendable (_ waited: Double) -> Void = { _ in }) {
        self.target = target
        self.interval = max(0.01, interval)
        self.thresholds = thresholds.filter { $0 > 0 }.sorted()
        self.repeatEvery = max(0, repeatEvery)
        self.now = now
        self.onStall = onStall
        self.onRecover = onRecover
    }

    deinit { stop() }

    /// No block is outstanding (for tests).
    var isIdle: Bool { state.withLock { $0.sentAt == nil } }
    /// The blocks sent so far (for tests).
    var sentCount: Int { state.withLock { $0.sent } }

    public func start() {
        state.withLock { s in
            guard s.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            s.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        state.withLock { s in
            s.timer?.cancel()
            s.timer = nil
            s.sentAt = nil
            s.reported = 0
            s.generation += 1
        }
    }

    /// One check (the timer calls it every `interval`; tests call it directly).
    func tick() {
        let t = now()
        var stalls: [Double] = []
        var send: Int?
        state.withLock { s in
            guard s.timer != nil else { return }
            if let sentAt = s.sentAt {
                let waited = t - sentAt
                while let next = threshold(s.reported), waited >= next {
                    s.reported += 1
                    stalls.append(waited)
                }
            } else {
                s.generation += 1
                s.sentAt = t
                s.reported = 0
                s.sent += 1
                send = s.generation
            }
        }
        for waited in stalls { onStall(waited) }
        if let generation = send {
            target.async { [weak self] in self?.ran(generation) }
        }
    }

    /// The wait at which the `index`-th report of a stall is due: the thresholds, then every `repeatEvery` after the last.
    private func threshold(_ index: Int) -> Double? {
        if index < thresholds.count { return thresholds[index] }
        guard repeatEvery > 0, let last = thresholds.last else { return nil }
        return last + Double(index - thresholds.count + 1) * repeatEvery
    }

    private func ran(_ generation: Int) {
        let t = now()
        queue.async { [weak self] in self?.answered(generation, at: t) }
    }

    private func answered(_ generation: Int, at t: Double) {
        let recovered: Double? = state.withLock { s in
            guard s.generation == generation, let sentAt = s.sentAt else { return nil }
            let reported = s.reported
            s.sentAt = nil
            s.reported = 0
            return reported > 0 ? t - sentAt : nil
        }
        if let waited = recovered { onRecover(waited) }
    }
}
