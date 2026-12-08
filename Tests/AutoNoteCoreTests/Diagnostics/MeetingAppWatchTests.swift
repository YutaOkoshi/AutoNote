import AppKit
import Foundation
import Synchronization
import Testing
@testable import AutoNoteCore

@Suite struct MeetingAppWatchTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func theRunningLineSaysSinceWhenEachMeetingAppRuns() {
        let line = MeetingAppWatch.runningLine([
            .init(bundleID: "us.zoom.xos", pid: 900, launched: now.addingTimeInterval(-750)),
            .init(bundleID: "com.microsoft.teams2", pid: 40),
        ], now: now)
        #expect(line == "meeting apps running: com.microsoft.teams2 pid 40, us.zoom.xos pid 900 since \(DiagnosticsCollector.localTime(now.addingTimeInterval(-750))) (12 min ago)")
        #expect(MeetingAppWatch.runningLine([], now: now) == "meeting apps running: none")
    }

    @Test func onlyMeetingAppsLeaveALine() {
        #expect(MeetingAppWatch.eventLine(.launched, bundleID: "us.zoom.xos", pid: 901) == "meeting app launched: us.zoom.xos pid 901")
        #expect(MeetingAppWatch.eventLine(.quit, bundleID: "us.zoom.xos", pid: 901) == "meeting app quit: us.zoom.xos pid 901")
        #expect(MeetingAppWatch.eventLine(.launched, bundleID: "com.apple.Safari", pid: 5) == nil)
        #expect(MeetingAppWatch.eventLine(.launched, bundleID: nil, pid: 5) == nil)
    }

    @Test func startWritesWhatRunsAndStopEndsTheListening() {
        let lines = Mutex<[String]>([])
        let center = NotificationCenter()
        let watch = MeetingAppWatch(center: center, write: { line in lines.withLock { $0.append(line) } })
        watch.start(running: [.init(bundleID: "us.zoom.xos", pid: 900)], now: now)
        #expect(lines.withLock { $0 } == ["meeting apps running: us.zoom.xos pid 900"])
        // This test process is not a meeting app: its launch leaves no line.
        center.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil,
                    userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
        #expect(lines.withLock { $0.count } == 1)
        watch.stop()
    }
}
