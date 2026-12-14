import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization

public protocol MicrophonePermissionChecking: Sendable {
    func status() -> MicrophonePermissionStatus
}

/// Reads the current microphone authorization. Never requests it (the app's first-run flow does that).
public struct AVMicrophonePermission: MicrophonePermissionChecking {
    public init() {}

    public func status() -> MicrophonePermissionStatus {
        switch AudioTrace.shared.call("AVCaptureDevice.authorizationStatus", "audio", quiet: true, { AVCaptureDevice.authorizationStatus(for: .audio) }) {
        case .authorized: .authorized
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .denied: .denied
        @unknown default: .denied
        }
    }
}

public struct InputFormat: Sendable, Equatable {
    public var sampleRate: Double
    public var channels: Int

    public init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate; self.channels = channels
    }
}

/// Microphone hardware behind `MicrophoneSource`. Calls arrive on the source's serial control queue, never concurrently.
public protocol MicrophoneEngine: AnyObject, Sendable {
    /// Builds the input graph for `deviceID` (nil = system default input) and returns its native format.
    func prepare(deviceID: AudioDeviceID?, voiceProcessing: Bool) throws -> InputFormat
    /// Starts delivering Float32 input into `ring`.
    func start(writingTo ring: AudioRingBuffer) throws
    /// Tears the graph down; `prepare` builds a new one. Safe to call when nothing is prepared.
    func stop()
    /// Whether the engine is running now. False after it stopped itself (e.g. on a configuration change mid-start).
    var isRunning: Bool { get }
    /// The input format the hardware reports now (it may differ from the one `prepare` returned after a change).
    func currentFormat() -> InputFormat?
    /// Called from any thread when the hardware configuration changes under the prepared graph
    /// (`AVAudioEngineConfigurationChange`). Set before `prepare`; kept across `stop` and `prepare`.
    func setConfigurationChangeHandler(_ handler: (@Sendable () -> Void)?)
    /// Default input / output for diagnostics (transport, rate, channels, running). No names.
    func routeDescription() -> String
    /// True when the prepared graph reads a device that is no longer the one to read (the default input changed under
    /// a graph that followed it, or its device disappeared) though it may still run with the same format.
    var needsRebuild: Bool { get }
    /// True while the engine runs on its own IO that keeps the input device in use as long as it runs and never stops
    /// itself on a configuration change (the HAL IOProc). Then a Bluetooth input needs no separate hold between
    /// rebuilds: the engine's IO keeps the headset on HFP. Read on the source's control queue.
    var keepsInputOpen: Bool { get }
}

extension MicrophoneEngine {
    public func routeDescription() -> String { "unavailable" }
    public var needsRebuild: Bool { false }
    public var keepsInputOpen: Bool { false }
}

/// `AVAudioEngine` input node with a tap that copies each buffer into the ring.
/// One instance belongs to exactly one `MicrophoneSource`; do not share it between sources.
public final class AVMicrophoneEngine: MicrophoneEngine, @unchecked Sendable {   // mutated only on the source's control queue
    private var engine: AVAudioEngine?
    private var format: AVAudioFormat?
    private var observer: (any NSObjectProtocol)?
    /// Read from the notification's thread, so behind a lock (in a class so the observer block can hold it).
    private final class HandlerBox: Sendable {
        let value = Mutex<(@Sendable () -> Void)?>(nil)
    }
    private let handler = HandlerBox()

    public init() {}

    public var isRunning: Bool { engine?.isRunning ?? false }

    public func currentFormat() -> InputFormat? {
        guard let engine else { return nil }
        let fmt = engine.inputNode.outputFormat(forBus: 0)   // what `prepare` read and the tap was installed with
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return nil }
        return InputFormat(sampleRate: fmt.sampleRate, channels: Int(fmt.channelCount))
    }

    public func setConfigurationChangeHandler(_ handler: (@Sendable () -> Void)?) {
        self.handler.value.withLock { $0 = handler }
    }

    public func routeDescription() -> String { AudioRoute.describeDefaults() }

    /// AVAudioEngine → voice processing (before the device) → current device → input format.
    public func prepare(deviceID: AudioDeviceID?, voiceProcessing: Bool) throws -> InputFormat {
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        let target = deviceID.map { "device #\($0)" } ?? "default input"
        let engine = AVAudioEngine()
        let input = AudioTrace.shared.call("AVAudioEngine.inputNode", target) { engine.inputNode }
        if voiceProcessing {
            do { try AudioTrace.shared.call("AVAudioInputNode.setVoiceProcessingEnabled", target) { try input.setVoiceProcessingEnabled(true) } } catch {
                throw AudioSourceError.coreAudio(call: "setVoiceProcessingEnabled", status: OSStatus(truncatingIfNeeded: (error as NSError).code))
            }
        }
        if var id = deviceID {
            guard let unit = input.audioUnit else {
                throw AudioSourceError.coreAudio(call: "AudioUnitSetProperty", status: kAudioUnitErr_Uninitialized)
            }
            let status = AudioTrace.shared.call("AudioUnitSetProperty(CurrentDevice)", target) {
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            }
            guard status == noErr else { throw AudioSourceError.coreAudio(call: "AudioUnitSetProperty", status: status) }
        }
        let fmt = AudioTrace.shared.call("AVAudioInputNode.outputFormat", target) { input.outputFormat(forBus: 0) }
        guard fmt.commonFormat == .pcmFormatFloat32, fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw AudioSourceError.unsupportedFormat
        }
        self.engine = engine
        self.format = fmt
        let handler = self.handler
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            handler.value.withLock { $0 }?()
        }
        return InputFormat(sampleRate: fmt.sampleRate, channels: Int(fmt.channelCount))
    }

    /// installTap → prepare → start.
    public func start(writingTo ring: AudioRingBuffer) throws {
        guard let engine, let format else { throw AudioSourceError.unsupportedFormat }
        let block = Self.makeTapBlock(ring: ring)
        AudioTrace.shared.call("AVAudioInputNode.installTap", "microphone") { engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format, block: block) }
        AudioTrace.shared.call("AVAudioEngine.prepare", "microphone") { engine.prepare() }
        do {
            try AudioTrace.shared.call("AVAudioEngine.start", "microphone") { try engine.start() }
        } catch {
            AudioTrace.shared.call("AVAudioInputNode.removeTap", "microphone") { engine.inputNode.removeTap(onBus: 0) }
            throw AudioSourceError.coreAudio(call: "AVAudioEngine.start", status: OSStatus(truncatingIfNeeded: (error as NSError).code))
        }
    }

    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let engine else { return }
        AudioTrace.shared.call("AVAudioInputNode.removeTap", "microphone") { engine.inputNode.removeTap(onBus: 0) }
        AudioTrace.shared.call("AVAudioEngine.stop", "microphone") { engine.stop() }
        self.engine = nil
        self.format = nil
    }

    /// The render-thread body: copy into the ring and nothing else (no locks, allocation, logging or I/O).
    nonisolated static func makeTapBlock(ring: AudioRingBuffer) -> AVAudioNodeTapBlock {
        { buffer, when in
            guard when.isHostTimeValid else { return }   // no timeline position; never stamp host time 0
            ring.write(buffer.audioBufferList, frameCount: Int(buffer.frameLength), hostTime: when.hostTime, sampleTime: Double(when.sampleTime))
        }
    }
}
