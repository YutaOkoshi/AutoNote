import Foundation
import CoreAudio

public struct TapSpec: Sendable, Equatable {
    public var excludeBundleIDs: [String]
    public var isPrivate: Bool = true
    public var muted: Bool = false

    public init(excludeBundleIDs: [String], isPrivate: Bool = true, muted: Bool = false) {
        self.excludeBundleIDs = excludeBundleIDs; self.isPrivate = isPrivate; self.muted = muted
    }
}

/// `tapOnly`: the aggregate holds only the tap. `withOutputClock`: also the default output device as main sub-device.
public enum AggregateLayout: Sendable {
    case tapOnly, withOutputClock
}

/// The Core Audio calls `ProcessTapSource` needs, one method per call, so the source can be tested with a fake.
public protocol TapHardware: Sendable {
    func createTap(_ spec: TapSpec) throws -> (id: AudioObjectID, uuid: String)
    func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription
    func defaultOutputDeviceUID() throws -> String
    /// What the aggregate's input stream delivers to an IOProc right now; nil when the system does not tell (or it has
    /// not exactly one input stream). Can differ from `tapFormat`. Read-only; called a few times a second.
    func inputStreamFormat(_ aggregate: AudioObjectID) -> AudioStreamBasicDescription?
    func createAggregate(_ description: [String: any Sendable]) throws -> AudioObjectID
    func createIOProc(_ device: AudioObjectID, queue: DispatchQueue, block: @escaping AudioDeviceIOBlock) throws -> AudioDeviceIOProcID
    func start(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws
    func stop(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws
    func destroyIOProc(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws
    func destroyAggregate(_ device: AudioObjectID) throws
    func destroyTap(_ tap: AudioObjectID) throws
    /// Default input / output for diagnostics (transport, rate, channels, running). No names.
    func routeDescription() -> String
    /// Whether some process other than this one and other than `excludingBundleIDs` runs audio output right now
    /// (what the tap would pick up). nil when the system does not tell. Read-only; called a few times a second.
    func otherProcessIsPlayingAudio(excludingBundleIDs: [String]) -> Bool?
    /// The same for audio input: some other process runs a microphone. One whose start hangs counts too: the log of the
    /// Mac where Zoom hung has it as "running input" all along (the header does not say so). Read-only.
    func otherProcessIsRunningInput(excludingBundleIDs: [String]) -> Bool?
    /// Something that changes when the default output device does (its UID); nil when unknown. Read-only; called a
    /// few times a second.
    func outputRouteToken() -> String?
}

extension TapHardware {
    public func inputStreamFormat(_ aggregate: AudioObjectID) -> AudioStreamBasicDescription? { nil }
    public func routeDescription() -> String { "unavailable" }
    public func otherProcessIsPlayingAudio(excludingBundleIDs: [String]) -> Bool? { nil }
    public func otherProcessIsRunningInput(excludingBundleIDs: [String]) -> Bool? { nil }
    public func outputRouteToken() -> String? { nil }
}

/// Production glue: each method maps 1:1 to a Core Audio call. Not unit-tested (needs a device).
public struct CoreAudioTapHardware: TapHardware {
    public init() {}

    private static func check(_ status: OSStatus, _ call: String) throws {
        guard status == noErr else { throw AudioSourceError.coreAudio(call: call, status: status) }
    }

    /// Runs one Core Audio call under `AudioTrace` (name, what it acts on, time, status) and throws on a failure.
    private static func traced(_ call: String, _ detail: String, _ body: () -> OSStatus) throws {
        try check(AudioTrace.shared.call(call, detail, body), call)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    public func createTap(_ spec: TapSpec) throws -> (id: AudioObjectID, uuid: String) {
        // Global stereo tap; `exclusive` is true for this initializer, so `bundleIDs` lists processes to leave out.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.name = "AutoNote system audio"
        desc.bundleIDs = spec.excludeBundleIDs
        desc.isPrivate = spec.isPrivate
        desc.muteBehavior = spec.muted ? .muted : .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        try Self.traced("AudioHardwareCreateProcessTap", "global stereo tap, excluding \(spec.excludeBundleIDs.joined(separator: ",")), \(spec.muted ? "muted" : "unmuted")") {
            AudioHardwareCreateProcessTap(desc, &tap)
        }
        return (tap, desc.uuid.uuidString)
    }

    public func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var addr = Self.address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try Self.traced("AudioObjectGetPropertyData(kAudioTapPropertyFormat)", "tap #\(tap)") {
            AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd)
        }
        return asbd
    }

    public func defaultOutputDeviceUID() throws -> String {
        var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try Self.check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device),
                       "AudioObjectGetPropertyData(kAudioHardwarePropertyDefaultOutputDevice)")
        var uidAddr = Self.address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try Self.check(AudioObjectGetPropertyData(device, &uidAddr, 0, nil, &size, &uid),
                       "AudioObjectGetPropertyData(kAudioDevicePropertyDeviceUID)")
        guard let uid else { throw AudioSourceError.deviceNotFound(uid: "") }
        return uid.takeRetainedValue() as String
    }

    public func createAggregate(_ description: [String: any Sendable]) throws -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        let dict = description as [String: Any] as NSDictionary
        let subDevices = (description[kAudioAggregateDeviceSubDeviceListKey] as? [Any])?.count ?? 0
        try Self.traced("AudioHardwareCreateAggregateDevice", "private, tap only: \(subDevices == 0 ? "yes" : "no, \(subDevices) sub-device(s)")") {
            AudioHardwareCreateAggregateDevice(dict as CFDictionary, &device)
        }
        return device
    }

    public func inputStreamFormat(_ aggregate: AudioObjectID) -> AudioStreamBasicDescription? {
        AudioTrace.shared.call("read input stream format", "tap aggregate #\(aggregate)", quiet: true) {
            guard let (count, asbd) = HALMicrophoneEngine.readStreamDescription(aggregate), count == 1 else { return nil }
            return asbd
        }
    }

    public func createIOProc(_ device: AudioObjectID, queue: DispatchQueue, block: @escaping AudioDeviceIOBlock) throws -> AudioDeviceIOProcID {
        var proc: AudioDeviceIOProcID?
        try Self.traced("AudioDeviceCreateIOProcIDWithBlock", "tap aggregate #\(device)") {
            AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue, block)
        }
        guard let proc else { throw AudioSourceError.coreAudio(call: "AudioDeviceCreateIOProcIDWithBlock", status: kAudioHardwareUnspecifiedError) }
        return proc
    }

    public func start(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws {
        try Self.traced("AudioDeviceStart", "tap aggregate #\(device)") { AudioDeviceStart(device, proc) }
    }

    public func stop(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws {
        try Self.traced("AudioDeviceStop", "tap aggregate #\(device)") { AudioDeviceStop(device, proc) }
    }

    public func destroyIOProc(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws {
        try Self.traced("AudioDeviceDestroyIOProcID", "tap aggregate #\(device)") { AudioDeviceDestroyIOProcID(device, proc) }
    }

    public func destroyAggregate(_ device: AudioObjectID) throws {
        try Self.traced("AudioHardwareDestroyAggregateDevice", "tap aggregate #\(device)") { AudioHardwareDestroyAggregateDevice(device) }
    }

    public func destroyTap(_ tap: AudioObjectID) throws {
        try Self.traced("AudioHardwareDestroyProcessTap", "tap #\(tap)") { AudioHardwareDestroyProcessTap(tap) }
    }

    public func routeDescription() -> String {
        AudioTrace.shared.call("read default devices", quiet: true) { AudioRoute.describeDefaults() }
    }

    public func outputRouteToken() -> String? {
        AudioTrace.shared.call("read default output device", quiet: true) { try? defaultOutputDeviceUID() }
    }

    /// The HAL's process objects (`kAudioHardwarePropertyProcessObjectList`) with `kAudioProcessPropertyIsRunningOutput`.
    /// Measured on macOS 27.2: true within 0.5 s of a process starting playback and false within 0.5 s of its end; a
    /// browser keeps it true for about 10 s after a pause, and for as long as a page plays digital silence.
    public func otherProcessIsPlayingAudio(excludingBundleIDs: [String]) -> Bool? {
        AudioTrace.shared.call("read processes running output", quiet: true) {
            Self.anotherProcess(runs: kAudioProcessPropertyIsRunningOutput, excludingBundleIDs)
        }
    }

    public func otherProcessIsRunningInput(excludingBundleIDs: [String]) -> Bool? {
        AudioTrace.shared.call("read processes running input", quiet: true) {
            Self.anotherProcess(runs: kAudioProcessPropertyIsRunningInput, excludingBundleIDs)
        }
    }

    private static func anotherProcess(runs selector: AudioObjectPropertySelector, _ excludingBundleIDs: [String]) -> Bool? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var listAddr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &listAddr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard !ids.isEmpty else { return false }
        guard AudioObjectGetPropertyData(system, &listAddr, 0, nil, &size, &ids) == noErr else { return nil }
        let me = getpid()
        for id in ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
            var runningAddr = address(selector)
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &runningAddr, 0, nil, &runningSize, &running) == noErr, running != 0 else { continue }
            var pidAddr = address(kAudioProcessPropertyPID)
            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(id, &pidAddr, 0, nil, &pidSize, &pid) == noErr, pid == me { continue }
            if !excludingBundleIDs.isEmpty {
                var bundleAddr = address(kAudioProcessPropertyBundleID)
                var bundle: Unmanaged<CFString>?
                var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                if AudioObjectGetPropertyData(id, &bundleAddr, 0, nil, &bundleSize, &bundle) == noErr, let bundle,
                   excludingBundleIDs.contains(bundle.takeRetainedValue() as String) { continue }
            }
            return true
        }
        return false
    }
}
