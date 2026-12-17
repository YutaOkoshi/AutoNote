import CoreAudio
import Synchronization
import AutoNoteCore

/// Records what is held; `builtIn` says whether the input is the built-in microphone.
public final class FakeDisplayAwakeHold: DisplayAwakeHolding, Sendable {
    private struct State {
        var builtIn: Bool
        var recording = false
        var held = false
        var taken = 0
        var dropped = 0
        var devices: [AudioDeviceID?] = []
    }

    private let state: Mutex<State>
    /// Held: `follow` blocks its caller (the source's control queue), like a hung Core Audio call.
    public let followHold = BlockingHold()

    public init(builtIn: Bool = true) { state = Mutex(State(builtIn: builtIn)) }

    public var builtIn: Bool {
        get { state.withLock { $0.builtIn } }
        set { state.withLock { $0.builtIn = newValue } }
    }
    public var isHeld: Bool { state.withLock { $0.held } }
    /// How often the hold went from off to on, and from on to off.
    public var takenCount: Int { state.withLock { $0.taken } }
    public var droppedCount: Int { state.withLock { $0.dropped } }
    /// The argument of every `follow` that returned.
    public var devices: [AudioDeviceID?] { state.withLock { $0.devices } }

    public func begin() { state.withLock { $0.recording = true } }

    public func follow(deviceID: AudioDeviceID?) {
        followHold.wait()
        state.withLock { s in
            s.devices.append(deviceID)
            Self.set(&s, s.recording && s.builtIn)
        }
    }

    public func end() {
        state.withLock { s in
            s.recording = false
            Self.set(&s, false)
        }
    }

    private static func set(_ s: inout State, _ held: Bool) {
        if held, !s.held { s.taken += 1 }
        if !held, s.held { s.dropped += 1 }
        s.held = held
    }
}
