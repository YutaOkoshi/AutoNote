import AppKit
import AutoNoteCore
import SwiftUI

/// Writes the main window's changes to the log (category `MainWindow`, also into `logs/audio.log`): the detail it
/// shows, its size after a resize, the screen it is on and that screen's scale, the screens, and the scroller style.
/// A freeze on 2026-12-25 could only be placed on a screen by reading the stack; these lines say it directly. The
/// meeting is named by its ID, never by its title.
///
/// It only observes: nothing here feeds a size back into the layout.
@MainActor
final class WindowLog {
    static let shared = WindowLog()

    private let log = AudioLog(category: "MainWindow")
    private weak var window: NSWindow?
    private var windowObservers: [any NSObjectProtocol] = []
    private var appObservers: [any NSObjectProtocol] = []
    private var pendingResize: Task<Void, Never>?
    private var resizes = 0
    private var lastWindowLine: String?
    private var lastScale: Double?

    /// Watches the screens and the scroller style (their lines come with `logLaunchState`).
    func start() {
        guard appObservers.isEmpty else { return }
        let center = NotificationCenter.default
        appObservers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { _ in
            MainActor.assumeIsolated { WindowLog.shared.screensChanged() }
        })
        appObservers.append(center.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil,
                                               queue: .main) { _ in
            MainActor.assumeIsolated { WindowLog.shared.scrollerChanged() }
        })
    }

    /// The screens, the scroller style and the window and detail so far, once the log file is open (`AudioLog.install`
    /// runs inside `AppEnvironment.make`; lines before it reach only the unified log).
    func logLaunchState() {
        let screens = WindowTrail.screens(Self.screens())
        log.notice("screens at launch: \(screens); scroller \(Self.scrollerStyle); \(WindowTrail.shared.summary)")
    }

    /// The detail column now shows `line` (`WindowTrail.detail`).
    func detail(_ line: String) {
        log.notice("detail: \(WindowTrail.shared.setDetail(line))")
    }

    /// The main window's view joined (or left) a window.
    func attach(_ window: NSWindow?) {
        guard window !== self.window else { return }
        for o in windowObservers { NotificationCenter.default.removeObserver(o) }
        windowObservers = []
        self.window = window
        guard let window else {
            log.notice("window: closed")
            WindowTrail.shared.setWindow("not open")
            return
        }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                                          NSWindow.didChangeBackingPropertiesNotification]
        for name in names {
            windowObservers.append(center.addObserver(forName: name, object: window, queue: .main) { note in
                let name = note.name
                MainActor.assumeIsolated { WindowLog.shared.windowChanged(name) }
            })
        }
        lastScale = window.backingScaleFactor
        writeWindow("window: opened")
    }

    private func windowChanged(_ name: Notification.Name) {
        guard let window else { return }
        switch name {
        case NSWindow.didChangeBackingPropertiesNotification:
            let scale = window.backingScaleFactor
            if scale != lastScale {
                log.notice("window: backing scale \(WindowTrail.scale(lastScale ?? 0))x -> \(WindowTrail.scale(scale))x")
                lastScale = scale
            }
        case NSWindow.didChangeScreenNotification:
            writeWindow("window: moved to another screen")
        default:
            // A drag gives a resize per frame: the watchdog's summary follows each one, the log line is written once
            // the size has stayed for half a second, with the count.
            WindowTrail.shared.setWindow(currentWindowLine(window))
            resizes += 1
            pendingResize?.cancel()
            pendingResize = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                WindowLog.shared.resizeSettled()
            }
        }
    }

    private func resizeSettled() {
        let count = resizes
        resizes = 0
        writeWindow("window: resized (\(count) step\(count == 1 ? "" : "s"))", skipIfUnchanged: true)
    }

    private func writeWindow(_ what: String, skipIfUnchanged: Bool = false) {
        guard let window else { return }
        let line = currentWindowLine(window)
        WindowTrail.shared.setWindow(line)
        if skipIfUnchanged, line == lastWindowLine { return }
        lastWindowLine = line
        log.notice("\(what): \(line)")
    }

    private func currentWindowLine(_ window: NSWindow) -> String {
        let size = window.contentRect(forFrameRect: window.frame).size
        let all = NSScreen.screens
        let index = window.screen.flatMap { s in all.firstIndex { $0 === s } }
        return WindowTrail.window(width: size.width, height: size.height, screenIndex: index, screens: all.count,
                                  screen: window.screen.map(Self.describe))
    }

    private func screensChanged() {
        log.notice("screens changed: \(WindowTrail.screens(Self.screens()))")
        if window != nil { writeWindow("window: after the screens changed") }
    }

    private func scrollerChanged() {
        log.notice("scroller style: \(Self.scrollerStyle)")
    }

    private static var scrollerStyle: String { NSScroller.preferredScrollerStyle == .legacy ? "legacy" : "overlay" }

    private static func screens() -> [WindowTrail.Screen] { NSScreen.screens.map(describe) }

    private static func describe(_ s: NSScreen) -> WindowTrail.Screen {
        WindowTrail.Screen(width: s.frame.width, height: s.frame.height, scale: s.backingScaleFactor)
    }
}

/// A zero-size view in the main window's background that tells `WindowLog` which window it is in.
struct WindowLogAttachment: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        /// Never takes a click.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            WindowLog.shared.attach(window)
        }
    }
}
