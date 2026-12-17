import Foundation

/// Makes the two audio sources of a recording. `RecordingSession` asks for a fresh source at every start and attach.
public protocol AudioSourceFactory: Sendable {
    func makeSystemSource(clock: MeetingClock) -> any AudioSource
    func makeMicrophoneSource(deviceUID: String?, clock: MeetingClock) -> any AudioSource
    /// For `manifest.device`. nil uid = the default input.
    func inputDevice(uid: String?) -> DeviceRef?
    /// Logs the audio route while a meeting records (diagnostics only). nil = no route logging.
    func makeRouteMonitor() -> (any AudioRouteMonitoring)?
}

extension AudioSourceFactory {
    public func makeRouteMonitor() -> (any AudioRouteMonitoring)? { nil }
}

/// Real hardware: a Core Audio process tap for system audio and `AVAudioEngine` for the microphone.
public struct LiveAudioSourceFactory: AudioSourceFactory {
    public let voiceProcessing: Bool
    public let tapLayout: AggregateLayout

    public init(voiceProcessing: Bool = false, tapLayout: AggregateLayout = .tapOnly) {
        self.voiceProcessing = voiceProcessing
        self.tapLayout = tapLayout
    }

    private static let logger = AudioLog(category: "RecordingSession")

    public func makeSystemSource(clock: MeetingClock) -> any AudioSource {
        Self.logger.notice("sources: system audio by a global process tap (aggregate layout: \(tapLayout == .tapOnly ? "tap only, no output device inside" : "tap plus the default output device")); microphone voice processing: \(voiceProcessing ? "on" : "off")")
        return ProcessTapSource(clock: clock, permission: TCCSystemAudioPermission(), layout: tapLayout)
    }

    public func makeMicrophoneSource(deviceUID: String?, clock: MeetingClock) -> any AudioSource {
        MicrophoneSource(deviceUID: deviceUID, clock: clock, voiceProcessing: voiceProcessing,
                         engine: RoutingMicrophoneEngine(), inputHold: CoreAudioBluetoothInputHold(),
                         displayHold: BuiltInMicrophoneDisplayHold())
    }

    public func inputDevice(uid: String?) -> DeviceRef? {
        AudioTrace.shared.call("look up input device", uid == nil ? "default" : "by uid", quiet: true) { CoreAudioDeviceLookup().deviceRef(forUID: uid) }
    }

    public func makeRouteMonitor() -> (any AudioRouteMonitoring)? { CoreAudioRouteMonitor() }
}
