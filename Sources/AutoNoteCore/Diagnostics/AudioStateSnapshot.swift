import Foundation
import CoreAudio

/// What the audio system looks like at one moment: every device, the default input and output, and every process
/// that has audio open. Read-only. Compared with the one before (`changes(since:)`) it tells what happened while a
/// meeting recorded — a device that appeared, a sample rate that moved, another app that opened the microphone.
///
/// Device names and process bundle identifiers are in here (a virtual device or a management tool is recognised by
/// its name), so it is written to the diagnostics file only. Bluetooth addresses are masked.
public struct AudioStateSnapshot: Sendable, Equatable {
    public struct Device: Sendable, Equatable {
        public var id: UInt32
        public var name: String
        public var uid: String
        public var manufacturer: String
        public var transport: String
        public var inputChannels: Int
        public var outputChannels: Int
        public var sampleRate: Int
        /// Some process runs IO on it.
        public var running: Bool
        /// The process that holds the device for itself (hog mode), or nil.
        public var hogPID: Int32?
        /// An aggregate device's active sub-devices, by `id` (which real devices it runs); empty for any other device.
        public var subDevices: [UInt32]

        public init(id: UInt32, name: String, uid: String, manufacturer: String = "", transport: String, inputChannels: Int,
                    outputChannels: Int, sampleRate: Int, running: Bool, hogPID: Int32? = nil, subDevices: [UInt32] = []) {
            self.id = id; self.name = name; self.uid = uid; self.manufacturer = manufacturer; self.transport = transport
            self.inputChannels = inputChannels; self.outputChannels = outputChannels; self.sampleRate = sampleRate
            self.running = running; self.hogPID = hogPID; self.subDevices = subDevices
        }

        var line: String {
            "#\(id) \"\(name)\" \(transport) in=\(inputChannels)ch out=\(outputChannels)ch \(sampleRate)Hz \(running ? "running" : "idle")"
                + (hogPID.map { " hog=pid \($0)" } ?? "")
                + (subDevices.isEmpty ? "" : " made of " + subDevices.map { "#\($0)" }.joined(separator: ","))
                + " uid=\(uid)" + (manufacturer.isEmpty ? "" : " by \"\(manufacturer)\"")
        }
    }

    public struct Process: Sendable, Equatable {
        public var pid: Int32
        public var bundleID: String
        public var runningInput: Bool
        public var runningOutput: Bool
        /// The devices it has open, by `Device.id`.
        public var devices: [UInt32]

        public init(pid: Int32, bundleID: String, runningInput: Bool, runningOutput: Bool, devices: [UInt32] = []) {
            self.pid = pid; self.bundleID = bundleID; self.runningInput = runningInput; self.runningOutput = runningOutput
            self.devices = devices
        }

        var isRunning: Bool { runningInput || runningOutput }
        var line: String {
            let io = [runningInput ? "input" : nil, runningOutput ? "output" : nil].compactMap { $0 }.joined(separator: "+")
            return "\(bundleID.isEmpty ? "(no bundle id)" : bundleID) pid \(pid) \(io.isEmpty ? "open, not running" : "running " + io)"
                + (devices.isEmpty ? "" : " on " + devices.map { "#\($0)" }.joined(separator: ","))
        }
    }

    public var devices: [Device]
    public var processes: [Process]
    public var defaultInput: UInt32?
    public var defaultOutput: UInt32?

    public init(devices: [Device], processes: [Process], defaultInput: UInt32?, defaultOutput: UInt32?) {
        self.devices = devices; self.processes = processes; self.defaultInput = defaultInput; self.defaultOutput = defaultOutput
    }

    /// Everything, one line each: for the start of a recording and for the diagnostics bundle.
    public func lines() -> [String] {
        var out = ["default input: \(describe(defaultInput))", "default output: \(describe(defaultOutput))",
                   "devices (\(devices.count)):"]
        out += devices.map { "  " + $0.line }
        let running = processes.filter(\.isRunning)
        out.append("processes with audio open: \(processes.count), running: \(running.count)")
        out += processes.sorted { ($0.isRunning ? 0 : 1, $0.bundleID) < ($1.isRunning ? 0 : 1, $1.bundleID) }.map { "  " + $0.line }
        return out
    }

    /// What differs from `old`, one line per difference; empty when nothing a reader cares about changed.
    public func changes(since old: AudioStateSnapshot) -> [String] {
        var out: [String] = []
        if defaultInput != old.defaultInput { out.append("default input: \(old.describe(old.defaultInput)) -> \(describe(defaultInput))") }
        if defaultOutput != old.defaultOutput { out.append("default output: \(old.describe(old.defaultOutput)) -> \(describe(defaultOutput))") }
        let before = Dictionary(old.devices.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for device in devices where before[device.id] == nil { out.append("device added: \(device.line)") }
        for device in old.devices where after[device.id] == nil { out.append("device removed: \(device.line)") }
        for device in devices {
            guard let was = before[device.id], was != device else { continue }
            var parts: [String] = []
            if was.sampleRate != device.sampleRate { parts.append("sample rate \(was.sampleRate) -> \(device.sampleRate) Hz") }
            if was.inputChannels != device.inputChannels { parts.append("input channels \(was.inputChannels) -> \(device.inputChannels)") }
            if was.outputChannels != device.outputChannels { parts.append("output channels \(was.outputChannels) -> \(device.outputChannels)") }
            if was.running != device.running { parts.append(device.running ? "now running" : "now idle") }
            if was.hogPID != device.hogPID { parts.append("hog \(was.hogPID.map { "pid \($0)" } ?? "none") -> \(device.hogPID.map { "pid \($0)" } ?? "none")") }
            if was.subDevices != device.subDevices {
                parts.append("made of \(was.subDevices.map { "#\($0)" }.joined(separator: ",")) -> \(device.subDevices.map { "#\($0)" }.joined(separator: ","))")
            }
            if was.transport != device.transport { parts.append("transport \(was.transport) -> \(device.transport)") }
            if was.name != device.name || was.uid != device.uid { parts.append("is now \(device.line)") }
            if !parts.isEmpty { out.append("device #\(device.id) \"\(device.name)\": " + parts.joined(separator: ", ")) }
        }
        let processesBefore = Dictionary(old.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let processesAfter = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        for process in processes {
            guard let was = processesBefore[process.pid] else { out.append("process opened audio: \(process.line)"); continue }
            if was != process { out.append("process changed: \(process.line) (was: \(was.line))") }
        }
        for process in old.processes where processesAfter[process.pid] == nil { out.append("process closed audio: \(process.line)") }
        return out
    }

    private func describe(_ id: UInt32?) -> String {
        guard let id else { return "none" }
        return devices.first { $0.id == id }?.line ?? "#\(id)"
    }

    /// A Bluetooth device's UID holds its address (`AA-BB-CC-DD-EE-FF:input`); the address is replaced, the rest kept.
    public static func maskAddresses(_ text: String) -> String {
        text.replacing(/(?:[0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}/, with: "xx-xx-xx-xx-xx-xx")
    }
}

// MARK: - Core Audio (production glue; needs the audio system, so it is not unit-tested)

extension AudioStateSnapshot {
    /// Reads the state now. Every read goes to the audio server; callers that must not wait run it under a bound.
    public static func capture() -> AudioStateSnapshot {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let devices = objectList(system, kAudioHardwarePropertyDevices).map { id in
            let hog = int32(id, kAudioDevicePropertyHogMode)
            return Device(id: id, name: string(id, kAudioObjectPropertyName) ?? "?",
                          uid: maskAddresses(string(id, kAudioDevicePropertyDeviceUID) ?? "?"),
                          manufacturer: string(id, kAudioObjectPropertyManufacturer) ?? "",
                          transport: transportName(CoreAudioHardware.uint32Prop(id, kAudioDevicePropertyTransportType)),
                          inputChannels: CoreAudioHardware.channelCount(id, kAudioObjectPropertyScopeInput),
                          outputChannels: CoreAudioHardware.channelCount(id, kAudioObjectPropertyScopeOutput),
                          sampleRate: Int((AudioRoute.nominalSampleRate(id) ?? 0).rounded()),
                          running: (CoreAudioHardware.uint32Prop(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0,
                          hogPID: hog.flatMap { $0 > 0 ? $0 : nil },
                          subDevices: objectList(id, kAudioAggregateDevicePropertyActiveSubDeviceList))
        }
        // Read without asking first whether the property exists (a failed read says the same), and the device list
        // only for a process that runs audio or is a meeting app (one waiting for its audio to start shows the device
        // it waits for, if macOS lists it then): this is read every few seconds for some forty processes.
        let processes = objectList(system, kAudioHardwarePropertyProcessObjectList).map { id in
            let input = (uint32(id, kAudioProcessPropertyIsRunningInput) ?? 0) != 0
            let output = (uint32(id, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0
            let bundleID = string(id, kAudioProcessPropertyBundleID) ?? ""
            return Process(pid: int32(id, kAudioProcessPropertyPID) ?? -1, bundleID: bundleID,
                           runningInput: input, runningOutput: output,
                           devices: input || output || MeetingAppWatch.isMeetingApp(bundleID) ? objectList(id, kAudioProcessPropertyDevices) : [])
        }
        return AudioStateSnapshot(devices: devices, processes: processes,
                                  defaultInput: AudioRoute.defaultDevice(kAudioHardwarePropertyDefaultInputDevice),
                                  defaultOutput: AudioRoute.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice))
    }

    /// The transport as a word; a type this code does not name is shown by its four characters.
    static func transportName(_ type: UInt32?) -> String {
        guard let type else { return "unknown" }
        let known = CoreAudioHardware.transport(coreAudio: type)
        return known == .unknown ? AudioTrace.fourCharacters(OSStatus(bitPattern: type)) : known.rawValue
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        int32(id, selector).map { UInt32(bitPattern: $0) }
    }

    private static func int32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int32? {
        var a = address(selector)
        var value: Int32 = 0
        var size = UInt32(MemoryLayout<Int32>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}
