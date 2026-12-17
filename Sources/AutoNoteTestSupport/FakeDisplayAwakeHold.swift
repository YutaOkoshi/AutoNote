import CoreAudio
import Synchronization
import AutoNoteCore

/// Records `hold` / `release`; `builtIn` says whether the input is the built-in microphone.
public final class FakeDisplayAwakeHold: DisplayAwakeHolding, Sendable {
    private struct State {
        var builtIn: Bool
        var held = false
        var taken = 0
        var dropped = 0
        var devices: [AudioDeviceID?] = []
    }

    private let state: Mutex<State>

    public init(builtIn: Bool = true) { state = Mutex(State(builtIn: builtIn)) }

    public var builtIn: Bool {
        get { state.withLock { $0.builtIn } }
        set { state.withLock { $0.builtIn = newValue } }
    }
    public var isHeld: Bool { state.withLock { $0.held } }
    /// How often the hold went from off to on, and from on to off.
    public var takenCount: Int { state.withLock { $0.taken } }
    public var droppedCount: Int { state.withLock { $0.dropped } }
    /// The argument of every `hold`.
    public var devices: [AudioDeviceID?] { state.withLock { $0.devices } }

    public func hold(deviceID: AudioDeviceID?) -> Bool {
        state.withLock { s in
            s.devices.append(deviceID)
            if s.builtIn, !s.held { s.taken += 1 }
            if !s.builtIn, s.held { s.dropped += 1 }
            s.held = s.builtIn
            return s.held
        }
    }

    public func release() {
        state.withLock { s in
            if s.held { s.dropped += 1 }
            s.held = false
        }
    }
}
