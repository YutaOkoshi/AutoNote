import Foundation
import CoreAudio
import AutoNoteCore

/// Records `TapHardware` calls and lets a test invoke the registered IOProc block with synthetic input.
public final class FakeTapHardware: TapHardware, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _lastTapSpec: TapSpec?
    private var _lastAggregateDescription: [String: any Sendable]?
    private var _failOn: String?
    private var _startDelay: Duration = .zero
    private var _format: AudioStreamBasicDescription
    private var _streamFormat: AudioStreamBasicDescription?
    private var _streamFormatWaitsForStart = false
    private var _running = false
    private var _othersPlaying: Bool?
    private var _othersRunningInput: Bool?
    private var _inputQuestions = 0
    private var _outputRoute: String?
    private var _lastExcludedBundleIDs: [String]?
    private var block: AudioDeviceIOBlock?

    /// Held: `start` does not return until released (like `AudioDeviceStart` waiting on the permission dialog).
    public let startHold = BlockingHold()
    /// Held: `stop` and each `destroy*` call do not return until released.
    public let teardownHold = BlockingHold()
    /// Held: `stop` alone does not return until released.
    public let stopHold = BlockingHold()
    /// Held: `destroyAggregate` alone does not return until released.
    public let destroyAggregateHold = BlockingHold()
    /// Held: `inputStreamFormat` does not return until released.
    public let streamFormatHold = BlockingHold()
    /// Held: `createTap` does not return until released (the tap it returns exists by then).
    public let createTapHold = BlockingHold()

    public static let tapID: AudioObjectID = 101
    public static let aggregateID: AudioObjectID = 202
    public static let tapUUID = "00000000-0000-0000-0000-00000000FA4E"
    private static let procID: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in noErr }

    public init() {
        _format = Self.float32(rate: 48_000, channels: 2)
    }

    public var calls: [String] { lock.withLock { _calls } }
    public var lastTapSpec: TapSpec? { lock.withLock { _lastTapSpec } }
    /// What the last `createAggregate` was asked to make.
    public var lastAggregateDescription: [String: any Sendable]? { lock.withLock { _lastAggregateDescription } }
    /// Name of the call (as recorded in `calls`) that throws `AudioSourceError.coreAudio`.
    public var failOn: String? {
        get { lock.withLock { _failOn } }
        set { lock.withLock { _failOn = newValue } }
    }
    /// Blocks the calling thread for this long inside `start` (a bring-up that takes a while; `startHold` for one that hangs).
    public var startDelay: Duration {
        get { lock.withLock { _startDelay } }
        set { lock.withLock { _startDelay = newValue } }
    }
    /// Default: 48 kHz / 2 ch / Float32 interleaved.
    public var format: AudioStreamBasicDescription {
        get { lock.withLock { _format } }
        set { lock.withLock { _format = newValue } }
    }

    /// What the aggregate's input stream says it delivers (not recorded in `calls`); nil: unknown. `fire` delivers it
    /// when it is set, otherwise `format`.
    public var streamFormat: AudioStreamBasicDescription? {
        get { lock.withLock { _streamFormat } }
        set { lock.withLock { _streamFormat = newValue } }
    }
    /// The stream cannot be read yet (nil) until `start` was called on the aggregate.
    public var streamFormatWaitsForStart: Bool {
        get { lock.withLock { _streamFormatWaitsForStart } }
        set { lock.withLock { _streamFormatWaitsForStart = newValue } }
    }
    public static func float32(rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * channels, mFramesPerPacket: 1, mBytesPerFrame: 4 * channels,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    /// What `otherProcessIsPlayingAudio` answers (not recorded in `calls`). Default nil: unknown.
    public var othersPlaying: Bool? {
        get { lock.withLock { _othersPlaying } }
        set { lock.withLock { _othersPlaying = newValue } }
    }
    /// The bundle IDs the last `otherProcessIsPlayingAudio` call left out; nil until it is called.
    public var lastExcludedBundleIDs: [String]? { lock.withLock { _lastExcludedBundleIDs } }

    /// What `otherProcessIsRunningInput` answers (not recorded in `calls`). Default nil: unknown.
    public var othersRunningInput: Bool? {
        get { lock.withLock { _othersRunningInput } }
        set { lock.withLock { _othersRunningInput = newValue } }
    }
    /// How often `otherProcessIsRunningInput` was asked.
    public var inputQuestions: Int { lock.withLock { _inputQuestions } }

    /// What `outputRouteToken` answers (not recorded in `calls`). Default nil: unknown.
    public var outputRoute: String? {
        get { lock.withLock { _outputRoute } }
        set { lock.withLock { _outputRoute = newValue } }
    }

    public func inputStreamFormat(_ aggregate: AudioObjectID) -> AudioStreamBasicDescription? {
        streamFormatHold.wait()
        return lock.withLock { _streamFormatWaitsForStart && !_running ? nil : _streamFormat }
    }

    public func outputRouteToken() -> String? { outputRoute }

    public func otherProcessIsPlayingAudio(excludingBundleIDs: [String]) -> Bool? {
        lock.withLock { _lastExcludedBundleIDs = excludingBundleIDs; return _othersPlaying }
    }

    public func otherProcessIsRunningInput(excludingBundleIDs: [String]) -> Bool? {
        lock.withLock { _inputQuestions += 1; return _othersRunningInput }
    }

    private func record(_ name: String, teardown: Bool = false) throws {
        let (fail, delay) = lock.withLock { () -> (Bool, Duration) in
            _calls.append(name)
            return (_failOn == name, name == "start" ? _startDelay : .zero)
        }
        if delay > .zero {
            let c = delay.components
            Thread.sleep(forTimeInterval: Double(c.seconds) + Double(c.attoseconds) / 1e18)
        }
        if teardown { teardownHold.wait() } else if name == "start" { startHold.wait() }
        if fail { throw AudioSourceError.coreAudio(call: name, status: -1) }
    }

    public func createTap(_ spec: TapSpec) throws -> (id: AudioObjectID, uuid: String) {
        lock.withLock { _lastTapSpec = spec }
        try record("createTap")
        createTapHold.wait()
        return (Self.tapID, Self.tapUUID)
    }

    public func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        try record("tapFormat")
        return format
    }

    public func defaultOutputDeviceUID() throws -> String {
        try record("defaultOutputDeviceUID")
        return "FakeOutputDevice"
    }

    public func createAggregate(_ description: [String: any Sendable]) throws -> AudioObjectID {
        lock.withLock { _lastAggregateDescription = description }
        try record("createAggregate")
        lock.withLock { _running = false }
        return Self.aggregateID
    }

    public func createIOProc(_ device: AudioObjectID, queue: DispatchQueue, block: @escaping AudioDeviceIOBlock) throws -> AudioDeviceIOProcID {
        try record("createIOProc")
        lock.withLock { self.block = block }
        return Self.procID
    }

    public func start(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws {
        try record("start")
        lock.withLock { _running = true }
    }
    public func stop(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws {
        try record("stop", teardown: true)
        stopHold.wait()
    }
    public func destroyIOProc(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws {
        try record("destroyIOProc", teardown: true)
        lock.withLock { block = nil }
    }
    public func destroyAggregate(_ device: AudioObjectID) throws {
        try record("destroyAggregate", teardown: true)
        destroyAggregateHold.wait()
    }
    public func destroyTap(_ tap: AudioObjectID) throws { try record("destroyTap", teardown: true) }

    /// Calls the registered IOProc block synchronously with `frames` interleaved Float32 frames all equal to `value`.
    /// Does nothing when no block is registered.
    public func fire(frames: Int, hostTime: UInt64, sampleTime: Double, value: Float) {
        guard let block = lock.withLock({ self.block }) else { return }
        let channels = Int((streamFormat ?? format).mChannelsPerFrame)
        var samples = [Float](repeating: value, count: frames * channels)
        var time = AudioTimeStamp()
        time.mHostTime = hostTime
        time.mSampleTime = sampleTime
        time.mFlags = [.hostTimeValid, .sampleTimeValid]
        var output = AudioBufferList()
        samples.withUnsafeMutableBytes { raw in
            var input = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            block(&time, &input, &time, &output, &time)
        }
    }
}
