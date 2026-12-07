import Foundation
import Synchronization
import AutoNoteCore

/// A system audio permission set by the test. `request` counts the call and answers with `answer`: the status then
/// becomes authorized or denied, as after the system dialog. With `answer` nil it never returns (an unanswered dialog).
/// With `recordsAnswer` false the status stays as it was (a request refused without any dialog).
public final class FakeSystemAudioPermission: SystemAudioPermissionChecking, Sendable {
    private struct State {
        var status: SystemAudioPermissionStatus
        var answer: Bool?
        var recordsAnswer: Bool
        var requests = 0
    }

    private let state: Mutex<State>

    public init(_ status: SystemAudioPermissionStatus, answer: Bool? = nil, recordsAnswer: Bool = true) {
        state = Mutex(State(status: status, answer: answer, recordsAnswer: recordsAnswer))
    }

    public var requestCount: Int { state.withLock { $0.requests } }

    public func status() -> SystemAudioPermissionStatus { state.withLock { $0.status } }

    public func request() async -> Bool {
        let answer = state.withLock { s -> Bool? in
            s.requests += 1
            if let answer = s.answer, s.recordsAnswer { s.status = answer ? .authorized : .denied }
            return s.answer
        }
        if let answer { return answer }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        return false
    }
}
