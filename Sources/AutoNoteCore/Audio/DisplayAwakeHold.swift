import Foundation
import CoreAudio
import IOKit.pwr_mgt
import Synchronization

/// Keeps the display from going to sleep by itself while the built-in microphone is recorded.
///
/// Why: macOS hands out the built-in microphone's audio only once the microphone's status is "allowed". Measured on
/// macOS 27.3: opened while the display was asleep, the status stayed "pending" and every sample was exactly zero; it
/// turned to "allowed", and sound came, when the display was turned on. A recording that opens the microphone again (a
/// rebuild) after the display went to sleep would therefore stay silent.
/// It never wakes a display that is asleep already, and does not stop anyone from turning the display off.
public protocol DisplayAwakeHolding: Sendable {
    /// Takes the hold when `deviceID` (nil = the default input now) is the built-in microphone, and releases it when it
    /// is any other input. Taking it again changes nothing. Returns whether it holds.
    func hold(deviceID: AudioDeviceID?) -> Bool
    /// Never waits for the audio system, so it works while a Core Audio call hangs.
    func release()
}

/// Holds nothing: the default of `MicrophoneSource`, for tests.
public struct NoDisplayAwakeHold: DisplayAwakeHolding {
    public init() {}
    public func hold(deviceID: AudioDeviceID?) -> Bool { false }
    public func release() {}
}

/// An IOKit power assertion. It belongs to the process: macOS drops it when AutoNote quits, crashes or is killed, and
/// no setting is changed.
public final class BuiltInMicrophoneDisplayHold: DisplayAwakeHolding, Sendable {
    /// What `pmset -g assertions` shows.
    static let assertionName = "AutoNote is recording with the built-in microphone"
    private static let logger = AudioLog(category: "MicrophoneSource")

    private let assertion = Mutex<IOPMAssertionID?>(nil)
    private let isBuiltIn: @Sendable (AudioDeviceID?) -> Bool

    public init(isBuiltIn: @escaping @Sendable (AudioDeviceID?) -> Bool = BuiltInMicrophoneDisplayHold.isBuiltInInput) {
        self.isBuiltIn = isBuiltIn
    }

    deinit { release() }

    public static let isBuiltInInput: @Sendable (AudioDeviceID?) -> Bool = { deviceID in
        guard let id = deviceID ?? AudioRoute.defaultDevice(kAudioHardwarePropertyDefaultInputDevice) else { return false }
        return CoreAudioHardware.transport(coreAudio: CoreAudioHardware.uint32Prop(id, kAudioDevicePropertyTransportType)) == .builtin
    }

    public func hold(deviceID: AudioDeviceID?) -> Bool {
        guard isBuiltIn(deviceID) else { release(); return false }
        return assertion.withLock { held in
            if held != nil { return true }
            var id = IOPMAssertionID(0)
            let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn), Self.assertionName as CFString, &id)
            guard status == kIOReturnSuccess else {
                // The recording goes on; only the display may go to sleep as before.
                Self.logger.error("display awake hold: not taken (\(status))")
                return false
            }
            held = id
            Self.logger.notice("display awake hold: taken (the built-in microphone records)")
            return true
        }
    }

    public func release() {
        assertion.withLock { held in
            guard let id = held else { return }
            held = nil
            let status = IOPMAssertionRelease(id)
            Self.logger.notice("display awake hold: released\(status == kIOReturnSuccess ? "" : " (status \(status))")")
        }
    }
}
