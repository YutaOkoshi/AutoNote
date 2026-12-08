import Foundation
import CoreAudio
import Synchronization
import os

/// One-line description of the default input and output devices for diagnostics: transport, nominal sample rate,
/// channel count and whether some process runs IO on it. Never a device name, UID or Bluetooth address.
public enum AudioRoute {
    static let logger = AudioLog(category: "AudioRoute")

    /// e.g. `in=bluetooth/16000Hz/1ch/running out=bluetooth/44100Hz/2ch/idle`.
    public static func describeDefaults() -> String {
        "in=\(describe(defaultDevice(kAudioHardwarePropertyDefaultInputDevice), scope: kAudioObjectPropertyScopeInput)) "
            + "out=\(describe(defaultDevice(kAudioHardwarePropertyDefaultOutputDevice), scope: kAudioObjectPropertyScopeOutput))"
    }

    static func describe(_ id: AudioObjectID?, scope: AudioObjectPropertyScope) -> String {
        guard let id else { return "none" }
        let transport = CoreAudioHardware.transport(coreAudio: CoreAudioHardware.uint32Prop(id, kAudioDevicePropertyTransportType)).rawValue
        let rate = nominalSampleRate(id).map { String(Int($0.rounded())) + "Hz" } ?? "?Hz"
        let channels = CoreAudioHardware.channelCount(id, scope)
        let running = CoreAudioHardware.uint32Prop(id, kAudioDevicePropertyDeviceIsRunningSomewhere).map { $0 != 0 ? "running" : "idle" } ?? "?"
        return "\(transport)/\(rate)/\(channels)ch/\(running)"
    }

    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static func nominalSampleRate(_ id: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr ? rate : nil
    }
}

/// Watches the route while a meeting records and logs one line per change. Read-only: it never changes a device.
public protocol AudioRouteMonitoring: Sendable {
    /// Logs the route at the start of `label` (a meeting ID) and begins listening.
    func start(label: String)
    /// Logs the route once more and stops listening. Idempotent.
    func stop()
}

/// Listens on the system object for default input / output changes and on the current default devices for nominal
/// sample rate changes (re-attached when a default changes). All listener blocks run on one serial queue.
///
/// It also writes the whole audio state (`AudioStateSnapshot`: every device, every process with audio open) to the
/// diagnostics file at the start, and then looks every `pollInterval` and writes what changed. Those reads are timed
/// like every other call (`AudioTrace`): a look that takes long says the audio server was slow to answer at that
/// moment, and once a minute the time of one look is written whatever it was.
///
/// The looks run on a queue of their own and `stop()` never waits for one: a read the audio server does not answer
/// must not hold up the end of a recording. A look that has not come back keeps the next one from starting.
public final class CoreAudioRouteMonitor: AudioRouteMonitoring, @unchecked Sendable {   // state touched only on `queue`
    private struct Listener {
        var object: AudioObjectID
        var address: AudioObjectPropertyAddress
        var block: AudioObjectPropertyListenerBlock
    }

    private let queue = DispatchQueue(label: "com.yutaokoshi.autonote.audioroute")
    private var label = ""
    private var systemListeners: [Listener] = []
    private var rateListeners: [Listener] = []
    private var active = false
    private let pollInterval: Double
    private let capture: @Sendable () -> AudioStateSnapshot
    private let log: @Sendable (String) -> Void
    private let pollQueue = DispatchQueue(label: "com.yutaokoshi.autonote.audioroute.poll", qos: .utility)
    /// Everything the looks share with `start` and `stop`. `generation` changes at every start and stop, so a look
    /// that comes back after its recording ended writes nothing.
    private struct Polling {
        var generation = 0
        var timer: (any DispatchSourceTimer)?
        var last: AudioStateSnapshot?
        var looks = 0
    }
    private let polling = Mutex(Polling())

    /// `pollInterval`: seconds between two looks at the audio state; 0 = never look (the listeners alone).
    /// `capture`: the read of the audio state (tests pass their own).
    /// `log`: where the state and its changes are written (the diagnostics file).
    public init(pollInterval: Double = 2, capture: @escaping @Sendable () -> AudioStateSnapshot = { AudioStateSnapshot.capture() },
                log: (@Sendable (String) -> Void)? = nil) {
        self.pollInterval = pollInterval
        self.capture = capture
        self.log = log ?? { line in AudioRoute.logger.fileOnly(line) }
    }

    deinit {
        polling.withLock { $0.timer?.cancel() }
        for l in systemListeners + rateListeners { Self.remove(l, queue) }
    }

    public func start(label: String) {
        let started = queue.sync { () -> Bool in
            guard !active else { return false }
            active = true
            self.label = label
            AudioRoute.logger.notice("\(label, privacy: .public): route at recording start \(Self.route(), privacy: .public)")
            for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
                let which = selector == kAudioHardwarePropertyDefaultInputDevice ? "input" : "output"
                if let l = add(AudioObjectID(kAudioObjectSystemObject), selector, { [weak self] in
                    self?.defaultChanged(which)
                }) { systemListeners.append(l) }
            }
            attachRateListeners()
            return true
        }
        if started { beginPolling(label: label) }
    }

    public func stop() {
        // First, and without waiting for a look under way.
        polling.withLock { p in
            p.generation += 1
            p.timer?.cancel(); p.timer = nil
            p.last = nil
        }
        queue.sync {
            guard active else { return }
            active = false
            for l in systemListeners + rateListeners { Self.remove(l, queue) }
            systemListeners = []; rateListeners = []
            AudioRoute.logger.notice("\(self.label, privacy: .public): route at recording end \(Self.route(), privacy: .public)")
        }
    }

    /// The route line, timed: `start` and `stop` run on the recording's own actor and wait for it.
    private static func route() -> String {
        AudioTrace.shared.call("read default devices", quiet: true) { AudioRoute.describeDefaults() }
    }

    // MARK: - On `pollQueue`

    /// The timer's handler runs on `pollQueue`, a serial queue: while one look waits for the audio server the next
    /// tick waits behind it (ticks that pile up are merged into one), so no two looks ever run at once.
    private func beginPolling(label: String) {
        guard pollInterval > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        let generation = polling.withLock { p -> Int in
            p.generation += 1
            p.timer?.cancel()
            p.timer = timer
            p.last = nil
            p.looks = 0
            return p.generation
        }
        timer.schedule(deadline: .now(), repeating: pollInterval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.look(generation, label: label) }
        timer.resume()
    }

    private func look(_ generation: Int, label: String) {
        guard let (first, timed) = polling.withLock({ p -> (Bool, Bool)? in
            guard p.generation == generation else { return nil }
            defer { p.looks += 1 }
            // The first look, and one a minute after it, leave their time in the log whatever it was.
            return (p.looks == 0, p.looks % max(1, Int((60 / pollInterval).rounded())) == 0)
        }) else { return }
        let capture = self.capture
        let state = AudioTrace.shared.call("read audio state", first ? "at recording start" : "", quiet: !timed) { capture() }
        let last = polling.withLock { p -> AudioStateSnapshot?? in
            guard p.generation == generation else { return nil }   // the recording ended while this look waited
            defer { p.last = state }
            return .some(p.last)
        }
        guard let last else { return }
        if let last {
            for change in state.changes(since: last) { log("\(label): \(change)") }
        } else {
            log("\(label): audio state at recording start")
            for line in state.lines() { log("  " + line) }
        }
    }

    /// Test hook: how many looks have started since the last `start`.
    var looksStarted: Int { polling.withLock { $0.looks } }

    private func defaultChanged(_ which: String) {
        guard active else { return }
        AudioRoute.logger.notice("\(self.label, privacy: .public): default \(which, privacy: .public) changed \(Self.route(), privacy: .public)")
        attachRateListeners()
    }

    private func rateChanged(_ which: String) {
        guard active else { return }
        AudioRoute.logger.notice("\(self.label, privacy: .public): \(which, privacy: .public) nominal sample rate changed \(Self.route(), privacy: .public)")
    }

    private func attachRateListeners() {
        for l in rateListeners { Self.remove(l, queue) }
        rateListeners = []
        let pairs: [(String, AudioObjectPropertySelector)] = [("input", kAudioHardwarePropertyDefaultInputDevice), ("output", kAudioHardwarePropertyDefaultOutputDevice)]
        var seen = Set<AudioObjectID>()
        for (which, selector) in pairs {
            guard let device = AudioRoute.defaultDevice(selector), seen.insert(device).inserted else { continue }
            if let l = add(device, kAudioDevicePropertyNominalSampleRate, { [weak self] in self?.rateChanged(which) }) {
                rateListeners.append(l)
            }
        }
    }

    private func add(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ body: @escaping () -> Void) -> Listener? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in body() }
        let queue = self.queue
        let status = AudioTrace.shared.call("AudioObjectAddPropertyListenerBlock", "route #\(object) \(AudioTrace.fourCharacters(OSStatus(bitPattern: selector)))", quiet: true) {
            AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
        }
        guard status == noErr else {
            AudioRoute.logger.error("route listener not added (status \(status, privacy: .public))")
            return nil
        }
        return Listener(object: object, address: address, block: block)
    }

    private static func remove(_ l: Listener, _ queue: DispatchQueue) {
        var address = l.address
        // Not a failure when the status is not 0: the listener was gone already (its device went away).
        _ = AudioTrace.shared.call("AudioObjectRemovePropertyListenerBlock", "route #\(l.object)", quiet: true) {
            AudioObjectRemovePropertyListenerBlock(l.object, &address, queue, l.block) == noErr
        }
    }
}
