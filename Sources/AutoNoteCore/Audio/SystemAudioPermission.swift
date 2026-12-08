import Foundation
import os

/// Whether this app may record system audio (the "Screen & System Audio Recording" privacy setting, audio only).
/// `unknown`: the system did not say (the check is unavailable); the source then goes ahead as if allowed.
public enum SystemAudioPermissionStatus: String, Sendable, Equatable {
    case authorized, denied, notDetermined, unknown
}

public protocol SystemAudioPermissionChecking: Sendable {
    /// Reads the permission. Never shows a dialog.
    func status() -> SystemAudioPermissionStatus
    /// Shows the system dialog while the permission is undetermined and returns the answer. It does not return
    /// before the dialog is answered, so callers bound their wait.
    func request() async -> Bool
}

/// Checks nothing: tests, and sources built without a checker.
public struct UncheckedSystemAudioPermission: SystemAudioPermissionChecking {
    public init() {}
    public func status() -> SystemAudioPermissionStatus { .unknown }
    public func request() async -> Bool { true }
}

/// Asks TCC directly, the way `AVCaptureDevice.authorizationStatus` does for the microphone.
///
/// Why: Core Audio has no call that reads this permission. Without one the only way to learn it is to create the tap
/// and start its device, and while the dialog is unanswered that start waits about 90 s inside the audio server
/// (and the teardown after it for minutes). TCC's own preflight answers at once and touches no audio.
/// `TCCAccessPreflight` / `TCCAccessRequest` are not in the public SDK, so they are looked up at run time; when
/// either is missing the status is `unknown` and the source behaves as it did before this check existed.
public struct TCCSystemAudioPermission: SystemAudioPermissionChecking {
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Request = @convention(c) (CFString, CFDictionary?, @convention(block) @escaping (Bool) -> Void) -> Void

    private static let logger = AudioLog(category: "ProcessTapSource")
    private static let service = "kTCCServiceAudioCapture"
    /// Both calls or neither: without the request an undetermined permission could never be asked for.
    private static let calls: (preflight: Preflight, request: Request)? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let preflight = dlsym(library, "TCCAccessPreflight"), let request = dlsym(library, "TCCAccessRequest") else { return nil }
        return (unsafeBitCast(preflight, to: Preflight.self), unsafeBitCast(request, to: Request.self))
    }()

    public init() {}

    public func status() -> SystemAudioPermissionStatus {
        guard let calls = Self.calls else {
            Self.logger.notice("system audio permission: the TCC calls were not found, nothing is checked")
            return .unknown
        }
        // As `Int`: 1 and 2 are answers (denied, not asked yet), not failed calls.
        let result = Int32(AudioTrace.shared.call("TCCAccessPreflight", Self.service, quiet: true) { Int(calls.preflight(Self.service as CFString, nil)) })
        // The raw value too: 1 is also what a service name TCC does not know gets, which a log can tell from a denial
        // only by what the privacy settings show.
        Self.logger.notice("system audio permission: TCC preflight = \(result, privacy: .public)")
        return Self.status(preflight: result)
    }

    /// TCC's preflight result: 0 granted, 1 denied, 2 not asked yet; anything else is not known to this code.
    /// The call is undocumented. Seen on macOS 27.2 from a process whose responsible app had been granted system
    /// audio and never asked about the camera: 0 for `kTCCServiceAudioCapture`, 2 for `kTCCServiceCamera`, 1 for a
    /// service name that does not exist. A fresh app (its own bundle identifier, never asked) got 2 for
    /// `kTCCServiceAudioCapture`, and `TCCAccessRequest` then made tccd put up the dialog (`AUTHREQ_PROMPTING`).
    /// A denial of system audio itself was not put to the test (it takes a click on that dialog).
    static func status(preflight result: Int32) -> SystemAudioPermissionStatus {
        switch result {
        case 0: .authorized
        case 1: .denied
        case 2: .notDetermined
        default: .unknown
        }
    }

    public func request() async -> Bool {
        guard let calls = Self.calls else { return false }
        Self.logger.notice("system audio permission: TCCAccessRequest sent (the system dialog)")
        let started = Date()
        let granted = await withCheckedContinuation { continuation in
            calls.request(Self.service as CFString, nil) { granted in continuation.resume(returning: granted) }
        }
        Self.logger.notice("system audio permission: TCCAccessRequest answered \(granted ? "granted" : "refused") after \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        return granted
    }
}
