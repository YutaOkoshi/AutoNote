import Foundation
import Synchronization

/// Times every call into the audio system and writes one line per call: its name, what it was called on, how long it
/// took and what came back.
///
/// Why: the calls go to the audio server (`coreaudiod`), which serves every app. When another app hangs while this
/// one records, the question is which call was under way and for how long. So:
/// - a call that took `slowSeconds` or longer is written as `SLOW` (error level);
/// - a call that has not come back after each of `stuckMarks` is written as `STUCK` while it still waits — the line
///   is there even if the call never returns and the app is quit;
/// - `inFlight()` lists the calls under way now (the diagnostics bundle holds it).
public final class AudioTrace: Sendable {
    public static let shared = AudioTrace()

    public struct Pending: Sendable, Equatable {
        public var name: String
        public var detail: String
        public var seconds: Double
    }

    private struct Call {
        var name: String
        var detail: String
        var started: UInt64
    }

    private struct State {
        var next: UInt64 = 0
        var calls: [UInt64: Call] = [:]
    }

    public let slowSeconds: Double
    public let stuckMarks: [Double]
    private let state = Mutex(State())
    private let write: @Sendable (_ error: Bool, _ line: String) -> Void
    private let now: @Sendable () -> UInt64
    private let schedule: @Sendable (_ after: Double, _ body: @escaping @Sendable () -> Void) -> Void

    private static let log = AudioLog(category: "AudioTrace")
    private static let timerQueue = DispatchQueue(label: "com.yutaokoshi.autonote.audiotrace", qos: .utility)

    /// `now`: monotonic nanoseconds. `schedule`: runs `body` once, `after` seconds from now, off the caller's thread.
    public init(slowSeconds: Double = 0.25, stuckMarks: [Double] = [2, 10, 60, 300],
                write: (@Sendable (Bool, String) -> Void)? = nil,
                now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                schedule: (@Sendable (Double, @escaping @Sendable () -> Void) -> Void)? = nil) {
        self.slowSeconds = slowSeconds
        self.stuckMarks = stuckMarks
        self.write = write ?? { error, line in
            if error { Self.log.error("\(line)") } else { Self.log.notice("\(line)") }
        }
        self.now = now
        self.schedule = schedule ?? { after, body in Self.timerQueue.asyncAfter(deadline: .now() + after, execute: body) }
    }

    /// Runs `body` and writes its line. `quiet`: only when it was slow, got stuck or threw (for reads that run several
    /// times a second). `detail` says what the call acted on; never a person's name.
    public func call<T>(_ name: String, _ detail: String = "", quiet: Bool = false, _ body: () throws -> T) rethrows -> T {
        let started = now()
        let id = state.withLock { s -> UInt64 in
            s.next += 1
            s.calls[s.next] = Call(name: name, detail: detail, started: started)
            return s.next
        }
        for mark in stuckMarks {
            schedule(mark) { [weak self] in self?.reportIfStuck(id, after: mark) }
        }
        defer { state.withLock { _ = $0.calls.removeValue(forKey: id) } }
        do {
            let value = try body()
            finish(name, detail, started: started, result: Self.describe(value), failed: Self.isFailure(value), quiet: quiet)
            return value
        } catch {
            finish(name, detail, started: started, result: "threw \(String(describing: error))", failed: true, quiet: false)
            throw error
        }
    }

    /// The calls that have not returned yet, longest first.
    public func inFlight() -> [Pending] {
        let at = now()
        return state.withLock { $0.calls.values.map { Pending(name: $0.name, detail: $0.detail, seconds: Self.seconds($0.started, at)) } }
            .sorted { $0.seconds > $1.seconds }
    }

    private func finish(_ name: String, _ detail: String, started: UInt64, result: String, failed: Bool, quiet: Bool) {
        let took = Self.seconds(started, now())
        let slow = took >= slowSeconds
        guard slow || failed || !quiet else { return }
        let line = "\(slow ? "SLOW " : "")call \(Self.label(name, detail)) -> \(result) in \(Self.milliseconds(took)) ms"
        write(slow || failed, line)
    }

    private func reportIfStuck(_ id: UInt64, after mark: Double) {
        guard let call = state.withLock({ $0.calls[id] }) else { return }
        write(true, "STUCK call \(Self.label(call.name, call.detail)) has not returned after \(Self.oneDecimal(Self.seconds(call.started, now()))) s")
    }

    private static func label(_ name: String, _ detail: String) -> String { detail.isEmpty ? name : "\(name) [\(detail)]" }
    private static func seconds(_ from: UInt64, _ to: UInt64) -> Double { to >= from ? Double(to - from) / 1e9 : 0 }
    private static func milliseconds(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1000) }
    private static func oneDecimal(_ seconds: Double) -> String { String(format: "%.1f", seconds) }

    static func describe<T>(_ value: T) -> String {
        switch value {
        case is Void: "ok"
        case let status as OSStatus: status == 0 ? "status=0" : "status=\(status) (\(fourCharacters(status)))"
        case let flag as Bool: flag ? "true" : "false"
        case let number as Int: "result=\(number)"     // an answer that is not a status (a permission state)
        default: "ok"
        }
    }

    private static func isFailure<T>(_ value: T) -> Bool {
        if let status = value as? OSStatus { status != 0 } else { false }
    }

    /// Core Audio's status codes are four characters as often as numbers (`'nope'`, `'!dev'`, `'stop'`).
    static func fourCharacters(_ status: OSStatus) -> String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian) { Array($0) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "no four-character code" }
        return "'" + String(decoding: bytes, as: UTF8.self) + "'"
    }
}
