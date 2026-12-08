import AppKit
import Foundation

/// Writes to the audio log when a meeting app is launched or quit, and which ones run at the start of the app and of
/// every recording.
///
/// Why: a meeting app that was running before a recording began and one launched during it do not behave alike (the
/// report this exists for: Zoom's "joining" spinner never ends while AutoNote runs, and a Zoom launched anew gets
/// in). With these lines the order — which was launched first, when the recording began, which was quit — is read
/// from the log and not asked of the person it happened to. Only the bundle identifier, pid and time: no window, no
/// meeting.
public final class MeetingAppWatch: @unchecked Sendable {   // `observers` is set in `start` and read in `stop`, both on the main thread
    public struct App: Sendable, Equatable {
        public var bundleID: String
        public var pid: Int32
        public var launched: Date?

        public init(bundleID: String, pid: Int32, launched: Date? = nil) {
            self.bundleID = bundleID; self.pid = pid; self.launched = launched
        }
    }

    public enum Event: String, Sendable { case launched, quit }

    /// Zoom, Teams (new and classic), Webex (meetings and the app), Slack (huddles). Not browsers: a browser is
    /// launched and quit for everything else too (the bundle's `process-start-times.txt` has when it was started).
    public static let bundleIDs: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams", "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark",
        "com.tinyspeck.slackmacgap",
    ]

    /// Zoom's helpers have identifiers of their own (`us.zoom.caphost`, `us.zoom.aomhost`, `us.zoom.CptHost`): some start
    /// when a meeting is joined. They show in the running line; macOS posts no launch or quit notification for them
    /// (they have no Dock icon), so they leave no event line.
    static func isMeetingApp(_ bundleID: String) -> Bool { bundleIDs.contains(bundleID) || bundleID.hasPrefix("us.zoom.") }

    private static let log = AudioLog(category: "App")
    private let center: NotificationCenter
    private let write: @Sendable (String) -> Void
    private let identify: @Sendable (Notification) -> (bundleID: String?, pid: Int32)
    private var observers: [any NSObjectProtocol] = []

    /// `identify`: which app a launch or quit notification is about (tests pass their own).
    public init(center: NotificationCenter = NSWorkspace.shared.notificationCenter, write: (@Sendable (String) -> Void)? = nil,
                identify: (@Sendable (Notification) -> (bundleID: String?, pid: Int32))? = nil) {
        self.center = center
        self.write = write ?? { line in Self.log.notice("\(line)") }
        self.identify = identify ?? { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            return (app?.bundleIdentifier, app?.processIdentifier ?? 0)
        }
    }

    /// Writes which meeting apps run now, then one line for each launch and quit. The time of such a line is when
    /// this app heard of it (on its main thread): late, or missing, when this app itself is stuck.
    public func start(running: [App] = MeetingAppWatch.running(), now: Date = Date()) {
        write(Self.runningLine(running, now: now))
        let write = self.write, identify = self.identify
        for (name, event) in [(NSWorkspace.didLaunchApplicationNotification, Event.launched), (NSWorkspace.didTerminateApplicationNotification, Event.quit)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { note in
                let app = identify(note)
                if let line = Self.eventLine(event, bundleID: app.bundleID, pid: app.pid) { write(line) }
            })
        }
    }

    public func stop() {
        for o in observers { center.removeObserver(o) }
        observers = []
    }

    /// nil for an app that is not a meeting app.
    static func eventLine(_ event: Event, bundleID: String?, pid: Int32) -> String? {
        guard let bundleID, isMeetingApp(bundleID) else { return nil }
        return "meeting app \(event.rawValue): \(bundleID) pid \(pid)"
    }

    /// `meeting apps running: us.zoom.xos pid 900 since 2026-12-08T18:48:31+09:00 (12 min ago)` or `… none`.
    public static func runningLine(_ apps: [App] = running(), now: Date = Date()) -> String {
        guard !apps.isEmpty else { return "meeting apps running: none" }
        return "meeting apps running: " + apps.sorted { ($0.bundleID, $0.pid) < ($1.bundleID, $1.pid) }.map { app in
            let since = app.launched.map { " since \(DiagnosticsCollector.localTime($0)) (\(max(0, Int(now.timeIntervalSince($0) / 60))) min ago)" } ?? ""
            return "\(app.bundleID) pid \(app.pid)\(since)"
        }.joined(separator: ", ")
    }

    public static func running() -> [App] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard let id = app.bundleIdentifier, isMeetingApp(id) else { return nil }
            return App(bundleID: id, pid: app.processIdentifier, launched: app.launchDate)
        }
    }
}
