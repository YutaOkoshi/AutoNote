import Foundation
import CoreAudio
import IOKit.pwr_mgt
import Synchronization

/// Keeps the display from going to sleep by itself while the built-in microphone is recorded.
///
/// Why: opened while the display is asleep, the built-in microphone may deliver only zeros. Measured once on macOS 27.3
/// with AutoNote's way of opening it: the microphone's status stayed "pending" and every sample was zero; it turned to
/// "allowed", and sound came, when the display was turned on. A recording that opens the microphone again (a rebuild)
/// after the display went to sleep can therefore stay silent.
/// It never wakes a display that is asleep already, and does not stop anyone from turning the display off.
public protocol DisplayAwakeHolding: Sendable {
    /// A recording starts: `follow` works from here to `end`.
    func begin()
    /// Holds the display when `deviceID` (nil = the default input now) is the built-in microphone, and lets go when it
    /// is any other input. Called right before the engine opens that input. Does nothing outside `begin` … `end`, so a
    /// call that was stuck behind a hung Core Audio call cannot take the hold after the recording.
    func follow(deviceID: AudioDeviceID?)
    /// The recording is over: lets go. Never waits for Core Audio.
    func end()
}

/// Holds nothing: the default of `MicrophoneSource`, for tests.
public struct NoDisplayAwakeHold: DisplayAwakeHolding {
    public init() {}
    public func begin() {}
    public func follow(deviceID: AudioDeviceID?) {}
    public func end() {}
}

/// An IOKit power assertion. It belongs to the process: macOS drops it when AutoNote quits, crashes or is killed, and
/// no setting is changed.
public final class BuiltInMicrophoneDisplayHold: DisplayAwakeHolding, Sendable {
    /// What `pmset -g assertions` shows.
    static let assertionName = "AutoNote is recording with the built-in microphone"
    private static let logger = AudioLog(category: "MicrophoneSource")

    private struct State {
        var recording = false
        var assertion: IOPMAssertionID?
    }
    private let state = Mutex(State())
    private let isBuiltIn: @Sendable (AudioDeviceID?) -> Bool

    public init(isBuiltIn: @escaping @Sendable (AudioDeviceID?) -> Bool = BuiltInMicrophoneDisplayHold.isBuiltInInput) {
        self.isBuiltIn = isBuiltIn
    }

    deinit { end() }

    public static let isBuiltInInput: @Sendable (AudioDeviceID?) -> Bool = { deviceID in
        guard let id = deviceID ?? AudioRoute.defaultDevice(kAudioHardwarePropertyDefaultInputDevice) else { return false }
        let transport = CoreAudioHardware.transport(coreAudio: CoreAudioHardware.uint32Prop(id, kAudioDevicePropertyTransportType))
        guard transport == .builtin else { return false }   // asks another microphone nothing more
        return isBuiltInMicrophone(
            transport: transport,
            uid: CoreAudioHardware.stringProp(id, kAudioDevicePropertyDeviceUID),
            dataSource: CoreAudioHardware.uint32Prop(id, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeInput))
    }

    /// A microphone plugged into the headphone jack has the transport "built-in" too; its UID and its data source
    /// (`emic`; the Mac's own is `imic`) tell it apart.
    static func isBuiltInMicrophone(transport: DeviceTransport, uid: String?, dataSource: UInt32?) -> Bool {
        let external: [UInt32] = [0x656D_6963, 0x6C69_6E65]   // 'emic', 'line'
        return transport == .builtin && uid != "BuiltInHeadphoneInputDevice" && !(dataSource.map(external.contains) ?? false)
    }

    public func begin() { state.withLock { $0.recording = true } }

    public func follow(deviceID: AudioDeviceID?) {
        let builtIn = isBuiltIn(deviceID)   // outside the lock: `end` must not wait for Core Audio
        state.withLock { s in
            guard s.recording, builtIn else { Self.letGo(&s); return }
            guard s.assertion == nil else { return }
            var id = IOPMAssertionID(0)
            let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn), Self.assertionName as CFString, &id)
            guard status == kIOReturnSuccess else {
                // The recording goes on; only the display may go to sleep as before.
                Self.logger.error("display awake hold: not taken (\(status))")
                return
            }
            s.assertion = id
            Self.logger.notice("display awake hold: taken (the built-in microphone records)")
        }
    }

    public func end() {
        state.withLock { s in
            s.recording = false
            Self.letGo(&s)
        }
    }

    private static func letGo(_ s: inout State) {
        guard let id = s.assertion else { return }
        s.assertion = nil
        let status = IOPMAssertionRelease(id)
        logger.notice("display awake hold: released\(status == kIOReturnSuccess ? "" : " (status \(status))")")
    }
}
