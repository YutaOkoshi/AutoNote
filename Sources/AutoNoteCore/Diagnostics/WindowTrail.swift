import CoreGraphics
import Foundation
import Synchronization

/// What the main window last showed and where it was, as short lines for the log (category `MainWindow`) and for
/// the main-thread watchdog's report: the detail (which screen, the meeting ID, never its title), the window's size
/// and screen, the screens and the scroller style. No names of meetings, people or displays.
public final class WindowTrail: Sendable {
    public static let shared = WindowTrail()

    public struct Screen: Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var scale: Double
        /// Connected but asleep (Core Graphics only; `NSScreen` lists the screens that draw).
        public var asleep: Bool
        public init(width: Double, height: Double, scale: Double, asleep: Bool = false) {
            self.width = width; self.height = height; self.scale = scale; self.asleep = asleep
        }
    }

    private struct State {
        var detail = "none"
        var window = "not open"
    }

    private let state = Mutex(State())

    public init() {}

    /// Records the detail line and returns it.
    @discardableResult public func setDetail(_ line: String) -> String {
        state.withLock { $0.detail = line }
        return line
    }

    /// Records the window line and returns it.
    @discardableResult public func setWindow(_ line: String) -> String {
        state.withLock { $0.window = line }
        return line
    }

    /// The last detail and window, for a report written from another thread.
    public var summary: String {
        state.withLock { "detail: \($0.detail); window: \($0.window)" }
    }

    // MARK: - Lines

    /// `processing 20261225-1015-7a4f`, `recording`, `empty`… The meeting is named by its ID only.
    public static func detail(_ kind: String, meeting: String? = nil) -> String {
        meeting.map { "\(kind) \($0)" } ?? kind
    }

    /// `1200x800 on screen 1 of 2 (1512x982 @2x)`; `off screen` when the window has no screen.
    public static func window(width: Double, height: Double, screenIndex: Int?, screens: Int, screen: Screen?) -> String {
        let size = "\(points(width))x\(points(height))"
        guard let screenIndex, let screen else { return "\(size) off screen" }
        return "\(size) on screen \(screenIndex + 1) of \(screens) (\(describe(screen)))"
    }

    /// `2 screens: 1512x982 @2x, 2560x1440 @1x`.
    public static func screens(_ screens: [Screen]) -> String {
        guard !screens.isEmpty else { return "no screens" }
        return "\(screens.count) screen\(screens.count == 1 ? "" : "s"): " + screens.map(describe).joined(separator: ", ")
    }

    /// The connected displays as Core Graphics sees them now, without the main thread (`NSScreen` needs it): for
    /// the watchdog's report, whose detail and window are the last values the main thread wrote before it stopped.
    /// The online list, not the active one: a display that is asleep is not active, and would drop out of the line.
    public static func currentScreens() -> [Screen] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let scale = mode.map { $0.width > 0 ? Double($0.pixelWidth) / Double($0.width) : 1 } ?? 1
            return Screen(width: bounds.width, height: bounds.height, scale: scale, asleep: CGDisplayIsAsleep(id) != 0)
        }
    }

    public static func describe(_ s: Screen) -> String {
        "\(points(s.width))x\(points(s.height)) @\(scale(s.scale))x" + (s.asleep ? " asleep" : "")
    }

    /// Whole points without a fraction, otherwise one decimal (a scaled display gives fractions).
    static func points(_ v: Double) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
    }

    public static func scale(_ v: Double) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.2g", v)
    }
}
