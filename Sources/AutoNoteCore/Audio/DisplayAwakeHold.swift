import Foundation
import CoreAudio
import CoreGraphics
import IOKit.pwr_mgt
import Synchronization

/// Turns the display on when the built-in microphone becomes the input of a recording, and keeps it from going to
/// sleep by itself while that microphone is recorded.
///
/// Why: opened while the display is asleep, the built-in microphone may deliver only zeros. Measured once on macOS 27.3
/// with AutoNote's way of opening it: the microphone's status stayed "pending" and every sample was zero; it turned to
/// "allowed", and sound came, when the display was turned on. A recording that opens the microphone again (a rebuild)
/// after the display went to sleep can therefore stay silent.
/// It does not unlock the Mac and does not stop anyone from turning the display off; a display turned off by hand while
/// the built-in microphone records stays off.
public protocol DisplayAwakeHolding: Sendable {
    /// A recording starts: `follow` works from here to `end`.
    func begin()
    /// Holds the display when `deviceID` (nil = the default input now) is the built-in microphone, and lets go when it
    /// is any other input. When the built-in microphone was not the input before (a start, or a change to it) and the
    /// display is off, also turns it on. Called right before the engine opens that input. Does nothing outside
    /// `begin` … `end`, so a call that was stuck behind a hung Core Audio call cannot take the hold after the recording.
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
        /// The built-in microphone is the input of this recording, as of the last `follow`.
        var builtIn = false
        var assertion: IOPMAssertionID?
    }
    private let state = Mutex(State())
    private let isBuiltIn: @Sendable (AudioDeviceID?) -> Bool
    private let displayIsAsleep: @Sendable () -> Bool
    private let wakeDisplay: @Sendable () -> Void

    public init(isBuiltIn: @escaping @Sendable (AudioDeviceID?) -> Bool = BuiltInMicrophoneDisplayHold.isBuiltInInput,
                displayIsAsleep: @escaping @Sendable () -> Bool = BuiltInMicrophoneDisplayHold.everyDisplayIsAsleep,
                wakeDisplay: @escaping @Sendable () -> Void = BuiltInMicrophoneDisplayHold.turnDisplayOn) {
        self.isBuiltIn = isBuiltIn; self.displayIsAsleep = displayIsAsleep; self.wakeDisplay = wakeDisplay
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

    /// False without a display (nothing to turn on).
    public static let everyDisplayIsAsleep: @Sendable () -> Bool = {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success, count > 0 else { return false }
        return ids.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    /// Tells macOS that someone is there, like a touch of the trackpad: the display goes on, a lock stays locked.
    /// macOS ends this by itself after its display sleep time. In the measurement above this call was made with the
    /// microphone already open: its status turned to "allowed" 0.03 s later and sound came, so the opening does not wait
    /// for the display.
    public static let turnDisplayOn: @Sendable () -> Void = {
        var id = IOPMAssertionID(0)
        let status = IOPMAssertionDeclareUserActivity(assertionName as CFString, kIOPMUserActiveLocal, &id)
        if status == kIOReturnSuccess {
            logger.notice("display awake hold: the display is off, asked macOS to turn it on")
        } else {
            logger.error("display awake hold: the display is off, macOS refused to turn it on (\(status))")
        }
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
        let becameInput = state.withLock { s -> Bool in
            guard s.recording, builtIn else { s.builtIn = false; Self.letGo(&s); return false }
            defer { s.builtIn = true }
            guard s.assertion == nil else { return !s.builtIn }
            var id = IOPMAssertionID(0)
            let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn), Self.assertionName as CFString, &id)
            guard status == kIOReturnSuccess else {
                // The recording goes on; only the display may go to sleep as before.
                Self.logger.error("display awake hold: not taken (\(status))")
                return !s.builtIn
            }
            s.assertion = id
            Self.logger.notice("display awake hold: taken (the built-in microphone records)")
            return !s.builtIn
        }
        // Only then: someone may have turned the display off by hand while this microphone records.
        if becameInput, displayIsAsleep() { wakeDisplay() }
    }

    public func end() {
        state.withLock { s in
            s.recording = false
            s.builtIn = false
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
