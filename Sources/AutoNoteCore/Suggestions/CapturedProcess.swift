import Darwin
import Foundation
import Synchronization

/// One run of a child whose output is kept in memory, up to a limit. Nothing goes through the disk: a child that never
/// stops writing would fill it within seconds, and a full disk stops the recording.
enum CapturedProcess {
    enum Ending: Equatable, Sendable {
        case exited(Int32)
        /// By a signal AutoNote did not send.
        case killed
        case timedOut, overLimit, cancelled
    }

    struct Output: Equatable, Sendable {
        var ending: Ending
        var stdout: Data
        var stderr: Data
    }

    /// The file descriptors the child writes its output and its errors to (for `>&8 2>&9`). Its own standard output and
    /// error go nowhere, so what a login shell prints on its way is not taken for the child's.
    static let stdoutFD: Int32 = 8
    static let stderrFD: Int32 = 9

    /// How long one look at the pipes waits before the exit, the time limit and the output limit are checked again.
    private static let turnMilliseconds: Int32 = 50

    /// Runs the child in its own process group. After `timeout` the group gets SIGTERM, then SIGKILL after `killGrace`.
    /// Over `outputLimit` (both streams together) and on a cancel of the calling task it gets SIGKILL at once; on a
    /// cancel that happens before `Task.cancel()` returns, so it also reaches the group when the app is about to exit.
    /// Whatever the child left running in its group is killed when it ends.
    static func run(arguments: [String], environment: [String: String], stdin: Data, timeout: Duration,
                    killGrace: Duration, outputLimit: Int) async throws -> Output {
        let out = try Pipe(), err = try Pipe()
        let pid = try ProcessGroupSpawner.spawn(arguments: arguments, environment: environment, stdin: stdin) { actions in
            for fd in [STDOUT_FILENO, STDERR_FILENO] { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_WRONLY, 0) }
            posix_spawn_file_actions_adddup2(&actions, out.writeFD, stdoutFD)
            posix_spawn_file_actions_adddup2(&actions, err.writeFD, stderrFD)
        }
        out.closeWriteEnd()
        err.closeWriteEnd()
        let group = ProcessGroup(pid: pid)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Output, Never>) in
                Thread.detachNewThread {
                    cont.resume(returning: follow(group, out, err, deadline: .now + timeout, killGrace: killGrace, limit: outputLimit))
                }
            }
        } onCancel: {
            group.stop(.cancelled, SIGKILL)
        }
    }

    /// Reads until the child has ended. The end of the pipes is not waited for: something the child started in a group
    /// of its own can hold them open for ever.
    private static func follow(_ group: ProcessGroup, _ out: Pipe, _ err: Pipe, deadline: ContinuousClock.Instant,
                               killGrace: Duration, limit: Int) -> Output {
        var killAt: ContinuousClock.Instant?
        while !group.hasExited() {
            var fds = [out, err].filter(\.isOpen).map { pollfd(fd: $0.readFD, events: Int16(POLLIN), revents: 0) }
            poll(&fds, nfds_t(fds.count), turnMilliseconds)
            for pipe in [out, err] { pipe.read(upTo: limit + 1 - out.data.count - err.data.count) }
            if out.data.count + err.data.count > limit {
                group.stop(.overLimit, SIGKILL)
                out.close()
                err.close()
            }
            if let at = killAt {
                if ContinuousClock.now >= at { group.signal(SIGKILL) }
            } else if ContinuousClock.now >= deadline {
                group.stop(.timedOut, SIGTERM)
                killAt = .now + killGrace
            }
        }
        group.signal(SIGKILL)   // what it left behind; the group is still the child's until it is reaped
        for pipe in [out, err] { pipe.read(upTo: limit + 1 - out.data.count - err.data.count) }
        let status = group.reap()
        let ending: Ending
        if let stopped = group.stopped {
            ending = stopped
        } else if out.data.count + err.data.count > limit {
            ending = .overLimit
        } else {
            // Normal exit: the low 7 bits are 0 and the code is in bits 8-15.
            ending = status != -1 && status & 0x7F == 0 ? .exited((status >> 8) & 0xFF) : .killed
        }
        return Output(ending: ending, stdout: out.data, stderr: err.data)
    }

    /// The reading end stays in AutoNote and never blocks; used by one thread at a time.
    private final class Pipe: @unchecked Sendable {
        let readFD: Int32
        private(set) var writeFD: Int32
        private(set) var isOpen = true
        private(set) var data = Data()

        /// Both ends are above the numbers the child uses, so giving it one cannot overwrite another.
        init() throws {
            var fds: [Int32] = [-1, -1]
            guard Darwin.pipe(&fds) == 0 else { throw SpawnError(call: "pipe", code: errno) }
            let high = fds.map { fcntl($0, F_DUPFD_CLOEXEC, CapturedProcess.stderrFD + 1) }
            let code = errno
            fds.forEach { Darwin.close($0) }
            guard high.allSatisfy({ $0 >= 0 }) else {
                high.filter { $0 >= 0 }.forEach { Darwin.close($0) }
                throw SpawnError(call: "fcntl", code: code)
            }
            (readFD, writeFD) = (high[0], high[1])
            _ = fcntl(readFD, F_SETFL, O_NONBLOCK)
        }

        deinit {
            close()
            closeWriteEnd()
        }

        func closeWriteEnd() {
            guard writeFD >= 0 else { return }
            Darwin.close(writeFD)
            writeFD = -1
        }

        func close() {
            guard isOpen else { return }
            isOpen = false
            Darwin.close(readFD)
        }

        /// Takes what is there now, at most `limit` bytes; closes at the end of the stream.
        func read(upTo limit: Int) {
            var left = limit
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while isOpen, left > 0 {
                let n = Darwin.read(readFD, &buffer, min(left, buffer.count))
                if n > 0 {
                    data.append(contentsOf: buffer[..<n])
                    left -= n
                } else if n == 0 {
                    close()
                } else if errno != EINTR {
                    if errno != EAGAIN { close() }
                    return
                }
            }
        }
    }
}

/// Signals a child's group for as long as its process id is the child's, i.e. until it is reaped.
private final class ProcessGroup: Sendable {
    private struct State { var reaped = false; var stopped: CapturedProcess.Ending? }

    private let pid: pid_t
    private let state = Mutex(State())

    init(pid: pid_t) { self.pid = pid }

    /// Why AutoNote stopped the child; nil when it ended by itself.
    var stopped: CapturedProcess.Ending? { state.withLock(\.stopped) }

    func signal(_ sig: Int32) {
        state.withLock { if !$0.reaped { kill(-pid, sig) } }
    }

    /// The first reason stays.
    func stop(_ why: CapturedProcess.Ending, _ sig: Int32) {
        state.withLock {
            guard !$0.reaped else { return }
            if $0.stopped == nil { $0.stopped = why }
            kill(-pid, sig)
        }
    }

    /// Leaves the exited child unreaped.
    func hasExited() -> Bool {
        var info = siginfo_t()
        let rc = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        return rc == -1 ? errno != EINTR : info.si_pid == pid
    }

    func reap() -> Int32 {
        state.withLock {
            $0.reaped = true
            return ProcessGroupSpawner.waitBlocking(pid)
        }
    }
}
