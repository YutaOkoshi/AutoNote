// zoom-hang-probe: the measuring program behind scripts/zoom-hang-check.sh (see docs/zoom-hang-check.md).
// It plays either AutoNote (keeps an input open with N IOProcs, the way AutoNote holds a Bluetooth headset while it
// records) or "another app" such as Zoom (starts the same input later and times how long the start takes).
// No windows, nothing written: callbacks are only counted. It never launches Zoom.
//
//   zoom-hang-probe list
//   zoom-hang-probe hold  --device bt|builtin|<id> --procs 1|2 --seconds S [--gap-ms 300]
//   zoom-hang-probe start --device bt|builtin|<id> --api ioproc|auhal|out|vpio [--run 3] [--timeout 30]
//                         [--buffer FRAMES] [--set-rate HZ]
// Lines that start with RESULT carry the call, its status (0 = ok, STUCK = did not return within --timeout) and seconds.
import Foundation
import CoreAudio
import AudioToolbox

setvbuf(stdout, nil, _IOLBF, 0)
let t0 = DispatchTime.now().uptimeNanoseconds
func ts() -> String { String(format: "%7.3f", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9) }
func log(_ s: String) { print("[\(ts())] \(s)") }

func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ zero: T) -> T? {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var v = zero; var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : nil
}
func name(_ d: AudioObjectID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &s) == noErr, let s else { return "?" }
    return s.takeRetainedValue() as String
}
func inputChannels(_ d: AudioObjectID) -> Int {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(d, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16); defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, raw) == noErr else { return 0 }
    return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
}
func devices() -> [AudioObjectID] {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
    return ids
}
func transport(_ d: AudioObjectID) -> UInt32 { prop(d, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0 }
func isBT(_ d: AudioObjectID) -> Bool { [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport(d)) }
func describe(_ d: AudioObjectID) -> String {
    let rate = prop(d, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)) ?? 0
    let running = prop(d, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0
    return "#\(d) \(name(d)) bt=\(isBT(d)) in=\(inputChannels(d)) rate=\(rate) runningSomewhere=\(running)"
}
func resolve(_ spec: String) -> AudioObjectID {
    let ins = devices().filter { inputChannels($0) > 0 }
    let pick: AudioObjectID?
    switch spec {
    case "bt": pick = ins.first(where: isBT)
    case "builtin": pick = ins.first { transport($0) == kAudioDeviceTransportTypeBuiltIn }
    default: pick = UInt32(spec)
    }
    guard let pick else { log("no input device for \(spec)"); exit(3) }
    return pick
}

var args = Array(CommandLine.arguments.dropFirst())
let mode = args.first ?? "list"
func opt(_ k: String, _ def: String) -> String {
    if let i = args.firstIndex(of: "--\(k)"), i + 1 < args.count { return args[i + 1] }
    return def
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0; private var lastNonZero = 0
    func add(_ nonZero: Bool) { lock.lock(); n += 1; if nonZero { lastNonZero += 1 }; lock.unlock() }
    func take() -> (Int, Int) { lock.lock(); defer { n = 0; lastNonZero = 0; lock.unlock() }; return (n, lastNonZero) }
}

func makeProc(_ d: AudioObjectID, _ q: DispatchQueue, _ c: Counter) -> AudioDeviceIOProcID {
    var proc: AudioDeviceIOProcID?
    let st = AudioDeviceCreateIOProcIDWithBlock(&proc, d, q) { _, input, _, _, _ in
        let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var nz = false
        if let f = b.first, let p = f.mData, f.mDataByteSize >= 4 { nz = p.load(as: Float.self) != 0 }
        c.add(nz)
    }
    guard st == noErr, let proc else { log("CreateIOProc failed \(st)"); exit(4) }
    return proc
}

/// Runs `body` on its own thread and waits; logs a line every 2 s while it has not returned.
func timed(_ label: String, timeout: Double, _ body: @escaping @Sendable () -> OSStatus) -> (OSStatus?, Double) {
    let sem = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var st: OSStatus? }
    let box = Box()
    let start = DispatchTime.now().uptimeNanoseconds
    Thread { box.st = body(); sem.signal() }.start()
    var waited = 0.0
    while sem.wait(timeout: .now() + 2) == .timedOut {
        waited += 2
        log("\(label): still waiting (\(Int(waited)) s)")
        if waited >= timeout { return (nil, waited) }
    }
    return (box.st, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
}

switch mode {
case "list":
    for d in devices() { print(describe(d)) }
    print("default output #\(prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, AudioObjectID(0)) ?? 0)")
    let def = prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, AudioObjectID(0)) ?? 0
    print("default input #\(def)")

case "hold":
    let d = resolve(opt("device", "bt")), procs = Int(opt("procs", "2"))!, secs = Double(opt("seconds", "40"))!
    let gap = Double(opt("gap-ms", "300"))! / 1000
    log("HOLD role: \(describe(d)) procs=\(procs)")
    // Same queues and order as AutoNote: the hold (userInitiated) first, the microphone engine (userInteractive) next.
    let queues = [DispatchQueue(label: "hold", qos: .userInitiated), DispatchQueue(label: "mic", qos: .userInteractive)]
    var opened: [(AudioDeviceIOProcID, Counter)] = []
    for i in 0..<procs {
        let c = Counter(), p = makeProc(d, queues[min(i, 1)], c)
        let (st, dt) = timed("hold AudioDeviceStart #\(i)", timeout: 30) { AudioDeviceStart(d, p) }
        log("hold proc #\(i) AudioDeviceStart -> \(st.map(String.init) ?? "STUCK") in \(String(format: "%.3f", dt)) s; \(describe(d))")
        opened.append((p, c))
        if i + 1 < procs { Thread.sleep(forTimeInterval: gap) }
    }
    log("HOLD READY")
    let end = Date().addingTimeInterval(secs)
    while Date() < end {
        Thread.sleep(forTimeInterval: 1)
        log("hold callbacks/s " + opened.enumerated().map { i, o in let (n, nz) = o.1.take(); return "#\(i)=\(n)(nz \(nz))" }.joined(separator: " ")
            + " rate=\(prop(d, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)) ?? 0)")
    }
    for (p, _) in opened.reversed() { AudioDeviceStop(d, p); AudioDeviceDestroyIOProcID(d, p) }
    log("hold released")

case "start":
    let d = resolve(opt("device", "bt")), api = opt("api", "ioproc")
    let run = Double(opt("run", "5"))!, timeout = Double(opt("timeout", "30"))!
    log("START role (\(api)): \(describe(d))")
    func setProp<T>(_ sel: AudioObjectPropertySelector, _ v: T, _ label: String) {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var val = v
        let (st, dt) = timed("set \(label)", timeout: timeout) { AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<T>.size), &val) }
        log("RESULT set \(label) -> \(st.map(String.init) ?? "STUCK") in \(String(format: "%.3f", dt)) s")
        if st == nil { exit(2) }
    }
    if let b = UInt32(opt("buffer", "")) { setProp(kAudioDevicePropertyBufferFrameSize, b, "BufferFrameSize=\(b)") }
    if let r = Float64(opt("set-rate", "")) { setProp(kAudioDevicePropertyNominalSampleRate, r, "NominalSampleRate=\(r)") }
    let c = Counter()
    if api == "ioproc" {
        let p = makeProc(d, DispatchQueue(label: "other", qos: .userInteractive), c)
        let (st, dt) = timed("other AudioDeviceStart", timeout: timeout) { AudioDeviceStart(d, p) }
        log("RESULT other AudioDeviceStart -> \(st.map(String.init) ?? "STUCK") in \(String(format: "%.3f", dt)) s")
        if st == nil { log("giving up (still blocked)"); exit(2) }
        for _ in 0..<Int(run) { Thread.sleep(forTimeInterval: 1); let (n, nz) = c.take(); log("other callbacks/s \(n) (nz \(nz))") }
        AudioDeviceStop(d, p); AudioDeviceDestroyIOProcID(d, p)
    } else if api == "vpio" {
        // Voice processing I/O on the default input and output: what call apps use (echo cancellation).
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_VoiceProcessingIO,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var unit: AudioUnit?
        AudioComponentInstanceNew(AudioComponentFindNext(nil, &desc)!, &unit)
        let u = unit!
        var one: UInt32 = 1
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
        var cb = AURenderCallbackStruct(inputProc: { ref, _, _, _, _, io in
            if let io { for b in UnsafeMutableAudioBufferListPointer(io) { if let m = b.mData { memset(m, 0, Int(b.mDataByteSize)) } } }
            Unmanaged<Counter>.fromOpaque(ref).takeUnretainedValue().add(false); return noErr
        }, inputProcRefCon: Unmanaged.passRetained(c).toOpaque())
        AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        let (ist, idt) = timed("other AudioUnitInitialize(vpio)", timeout: timeout) { AudioUnitInitialize(u) }
        log("RESULT other AudioUnitInitialize(vpio) -> \(ist.map(String.init) ?? "STUCK") in \(String(format: "%.3f", idt)) s")
        if ist == nil { log("giving up (still blocked)"); exit(2) }
        let (st, dt) = timed("other AudioOutputUnitStart(vpio)", timeout: timeout) { AudioOutputUnitStart(u) }
        log("RESULT other AudioOutputUnitStart(vpio) -> \(st.map(String.init) ?? "STUCK") in \(String(format: "%.3f", dt)) s")
        if st == nil { log("giving up (still blocked)"); exit(2) }
        for _ in 0..<Int(run) { Thread.sleep(forTimeInterval: 1); let (n, _) = c.take(); log("other output renders/s \(n)") }
        AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u)
    } else if api == "out" {
        // IOProc on the default output device (the headset's output while it is the default output).
        let o = prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, AudioObjectID(0)) ?? 0
        log("default output #\(o) \(name(o)) bt=\(isBT(o))")
        let p = makeProc(o, DispatchQueue(label: "other", qos: .userInteractive), c)
        let (st, dt) = timed("other AudioDeviceStart(out)", timeout: timeout) { AudioDeviceStart(o, p) }
        log("RESULT other AudioDeviceStart(out) -> \(st.map(String.init) ?? "STUCK") in \(String(format: "%.3f", dt)) s")
        if st == nil { log("giving up (still blocked)"); exit(2) }
        for _ in 0..<Int(run) { Thread.sleep(forTimeInterval: 1); let (n, _) = c.take(); log("other callbacks/s \(n)") }
        AudioDeviceStop(o, p); AudioDeviceDestroyIOProcID(o, p)
    } else {
        // AUHAL with input enabled, output disabled: what many apps (and AVAudioEngine's input node) sit on.
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var unit: AudioUnit?
        AudioComponentInstanceNew(AudioComponentFindNext(nil, &desc)!, &unit)
        let u = unit!
        var one: UInt32 = 1, zero: UInt32 = 0, dev = d
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4)
        let ctx = Unmanaged.passRetained(c).toOpaque()
        var cb = AURenderCallbackStruct(inputProc: { ref, _, _, _, _, _ in
            Unmanaged<Counter>.fromOpaque(ref).takeUnretainedValue().add(false); return noErr
        }, inputProcRefCon: ctx)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        log("AudioUnitInitialize -> \(AudioUnitInitialize(u))")
        let (st, dt) = timed("other AudioOutputUnitStart", timeout: timeout) { AudioOutputUnitStart(u) }
        log("RESULT other AudioOutputUnitStart -> \(st.map(String.init) ?? "STUCK") in \(String(format: "%.3f", dt)) s")
        if st == nil { log("giving up (still blocked)"); exit(2) }
        for _ in 0..<Int(run) { Thread.sleep(forTimeInterval: 1); let (n, _) = c.take(); log("other input callbacks/s \(n)") }
        AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u)
    }
    log("other released; \(describe(d))")

default:
    print("usage: list | hold | start"); exit(1)
}
